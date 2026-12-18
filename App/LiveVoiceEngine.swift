import AVFoundation
import Foundation
import HerdrKit
import Observation

/// Full duplex for one live call. Keep the graph and its lifecycle on the main
/// actor. The input tap owns the converter and never waits for SSH or the UI.
@MainActor @Observable
final class LiveVoiceEngine {
    let mic = VoiceLevelMeter()
    let playback = VoiceLevelMeter()
    private(set) var route = "Speaker"
    // Observe the actual capture policy through this single main-actor
    // setter. A hold lasts through startup of the replacement graph.
    private(set) var interrupted: Bool {
        get {
            access(keyPath: \.interrupted)
            return channel?.microphone.interruptionHold ?? false
        }
        set {
            withMutation(keyPath: \.interrupted) { channel?.setInterruptionHold(newValue) }
        }
    }
    private(set) var ownsAudioSession = false
    var onFailure: ((String) -> Void)?

    private var channel: VoiceCallChannel?
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var player: AVAudioPlayerNode?
    @ObservationIgnored private var micWriter: Task<Void, Never>?
    private typealias Route = VoiceAudioRoute<AVAudioFormat>
    @ObservationIgnored private var runningRoute: Route?
    @ObservationIgnored private var configuring = false
    @ObservationIgnored private var interruptionNumber = 0
    @ObservationIgnored private var quietUntil = ContinuousClock.now
    @ObservationIgnored private var routeCheck: Task<Void, Never>?
    @ObservationIgnored private var pendingRoute: Route.Reason?
    @ObservationIgnored private var rebuilds: [ContinuousClock.Instant] = []
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var speakerRate = 24_000
    @ObservationIgnored private var pendingPlayback = Data()
    @ObservationIgnored private var queuedFrames = 0

    static func permission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { continuation.resume(returning: $0) }
        }
    }

    func start(channel: VoiceCallChannel) throws {
        self.channel = channel
        observeSession()
        try prepare()
    }

    private static var routingOptions: AVAudioSession.CategoryOptions {
        #if targetEnvironment(macCatalyst)
        return []
        #else
        guard !ProcessInfo.processInfo.isiOSAppOnMac else { return [] }
        var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetoothA2DP]
        if #available(iOS 26.0, *) {
            options.insert(.allowBluetoothHFP)
        } else {
            options.insert(.allowBluetooth)
        }
        return options
        #endif
    }

    private static func configure(_ session: AVAudioSession) throws {
        // Macs use the system's input and output. On mobile, a route can
        // reject the optional speaker or Bluetooth profiles.
        let options = routingOptions
        if !options.isEmpty {
            do {
                try session.setCategory(.playAndRecord, mode: .voiceChat, options: options)
                return
            } catch { /* Retry with system routing. */ }
        }
        do {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [])
        } catch {
            // Keep full duplex and enable voice processing on the input
            // node even when the device rejects the session's chat mode.
            try session.setCategory(.playAndRecord, mode: .default, options: [])
        }
    }

    private func prepare() throws {
        guard let channel else { return }
        let previousInterruption = interruptionNumber
        configuring = true
        defer {
            configuring = false
            quietUntil = .now + .milliseconds(400)
            if previousInterruption != interruptionNumber { tearDownGraph() }
        }
        tearDownGraph()
        let session = AVAudioSession.sharedInstance()
        try Self.configure(session)
        try session.setActive(true)
        ownsAudioSession = true
        let engine = AVAudioEngine()
        let input = engine.inputNode
        try input.setVoiceProcessingEnabled(true)
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              engine.outputNode.inputFormat(forBus: 0).channelCount > 0,
              let speaker = AVAudioFormat(standardFormatWithSampleRate: Double(speakerRate), channels: 1)
        else { throw CocoaError(.featureUnsupported) }

        // The mixer converts mono Float32 at the host rate to the device's
        // output format, including when switching to a Bluetooth headset.
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: speaker)
        self.engine = engine
        self.player = player
        mic.begin()
        playback.begin()
        let inputLevel = VoiceLevelRelay()
        let outputLevel = VoiceLevelRelay()
        inputLevel.handler = { [weak self] in self?.mic.push($0) }
        outputLevel.handler = { [weak self] in self?.playback.push($0) }
        player.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
            outputLevel.publish(VoiceLevelRelay.rms(of: buffer))
        }

        let (audio, sink) = AsyncStream<VoiceCallMicrophone.Chunk>.makeStream(bufferingPolicy: .bufferingNewest(10))
        micWriter = Task.detached {
            for await chunk in audio {
                guard !Task.isCancelled else { return }
                await channel.send(mic: chunk)
            }
        }
        engine.prepare()
        // Every graph starts closed. Only a running unit can receive policy
        // writes, on this same actor. resetInput unbinds it before teardown.
        input.isVoiceProcessingInputMuted = true
        try engine.start()
        let microphone = channel.microphone
        microphone.bindSource(mute: { muted in
            input.isVoiceProcessingInputMuted = muted
        }, removeTap: {
            input.removeTap(onBus: 0)
        }, installTap: { [weak self, weak microphone] id in
            // Fresh converter per tap. A delayed callback may still be using
            // the previous converter when this one starts.
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0,
                  let converter = PCM16k(from: format) else {
                // Avoid tearing down the graph reentrantly during bind.
                Task { @MainActor [weak self, weak input] in
                    guard let self, let input, self.engine?.inputNode === input else { return }
                    self.onFailure?("Couldn't convert microphone audio.")
                }
                return false
            }
            input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate / 50),
                             format: format) { [weak microphone] buffer, _ in
                guard let microphone, microphone.isCapturing(tapID: id) else { return }
                inputLevel.publish(VoiceLevelRelay.rms(of: buffer))
                guard let bytes = converter.convert(buffer) else { return }
                for chunk in microphone.append(bytes, generation: id) { sink.yield(chunk) }
            }
            return true
        })
        runningRoute = hardwareRoute(engine)
        updateRoute()
    }

    func useSpeakerRate(_ rate: Int) {
        guard rate != speakerRate, (8_000...96_000).contains(rate) else { return }
        // Pending samples belong to the previous format. A held call will
        // build at the latest announced rate on interruption end.
        pendingPlayback.removeAll()
        speakerRate = rate
        recover()
    }

    func play(_ bytes: Data) {
        guard channel != nil, !bytes.isEmpty, bytes.count.isMultiple(of: 2),
              bytes.count / 2 <= speakerRate else { return }
        if !interrupted, !configuring, let player, engine?.isRunning == true,
           player.outputFormat(forBus: 0).sampleRate == Double(speakerRate) {
            schedule(bytes, on: player)
            return
        }
        // Keep up to one second at the announced rate while the graph
        // catches up, including a rate change during an interruption.
        pendingPlayback.append(bytes)
        let excess = pendingPlayback.count - 2 * speakerRate
        if excess > 0 { pendingPlayback.removeFirst(excess) }
        if !configuring { recover() }
    }

    private func schedule(_ bytes: Data, on player: AVAudioPlayerNode) {
        let count = bytes.count / 2
        // A normally paced burst never queues more than ~600 ms. Bound a
        // backlog after a stalled network or UI, so barge-in stays responsive.
        guard queuedFrames < speakerRate, count <= speakerRate else { return }
        let lead = queuedFrames == 0 ? speakerRate * 150 / 1000 : 0
        let length = AVAudioFrameCount(lead + count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: player.outputFormat(forBus: 0), frameCapacity: length),
              let samples = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = length
        // The first buffer after each gap carries the jitter allowance. Even
        // a single short utterance plays without waiting for another packet.
        samples.initialize(repeating: 0, count: lead)
        bytes.withUnsafeBytes { raw in
            for i in 0..<count {
                let value = raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                samples[lead + i] = Float(Int16(littleEndian: value)) / 32768
            }
        }
        queuedFrames += Int(length)
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self, weak player] _ in
            Task { @MainActor in
                guard let self, let player, self.player === player else { return }
                self.queuedFrames -= Int(length)
            }
        }
        if !player.isPlaying { player.play() }
    }

    /// The final A and S frames can arrive together. Silence the mic now,
    /// keeping the output graph alive only for buffers already scheduled.
    func drainPlayback() async {
        stopObserving()
        stopCapture()
        guard let player else { return }
        let deadline = ContinuousClock.now + .seconds(2)
        while self.player === player, queuedFrames > 0, ContinuousClock.now < deadline {
            do { try await Task.sleep(until: min(deadline, ContinuousClock.now + .milliseconds(20)),
                                      clock: .continuous) } catch { return }
        }
    }

    func stop() {
        guard channel != nil else { return }
        channel?.microphone.endCapture()
        stopObserving()
        tearDownGraph()
        channel = nil
        rebuilds.removeAll()
        pendingPlayback.removeAll()
        speakerRate = 24_000
        route = "Speaker"
        if ownsAudioSession {
            ownsAudioSession = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func cancelRouteCheck() {
        routeCheck?.cancel()
        routeCheck = nil
        pendingRoute = nil
    }

    private func stopObserving() {
        cancelRouteCheck()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
    }

    private func stopCapture() {
        guard let micWriter else { return }
        channel?.microphone.resetInput()
        micWriter.cancel()
        self.micWriter = nil
        mic.end()
    }

    private func tearDownGraph() {
        stopCapture()
        engine?.stop()
        player?.removeTap(onBus: 0)
        player?.stop()
        player = nil
        engine = nil
        runningRoute = nil
        queuedFrames = 0
        playback.end()
    }

    private func updateRoute() {
        let output = AVAudioSession.sharedInstance().currentRoute.outputs.first
        route = output?.portType == .builtInSpeaker ? "Speaker" : (output?.portName ?? "System")
    }

    private func observeSession() {
        let center = NotificationCenter.default
        for name in [AVAudioSession.interruptionNotification, AVAudioSession.routeChangeNotification,
                     AVAudioSession.mediaServicesWereResetNotification, .AVAudioEngineConfigurationChange] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated { self?.handle(note) }
            })
        }
    }

    private func handle(_ note: Notification) {
        guard let channel, !observers.isEmpty else { return }
        if note.name == AVAudioSession.interruptionNotification {
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let kind = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            if kind == .began {
                // A new interruption can arrive inside engine.start(), even
                // when resuming a previous one. Hold immediately. Only graph
                // teardown must wait for the in-progress startup to return.
                interruptionNumber &+= 1
                interrupted = true
                cancelRouteCheck()
                if !configuring { tearDownGraph() }
                return
            }
            guard kind == .ended, interrupted else { return }
        }
        if configuring {
            let current = interruptionNumber
            Task { @MainActor [weak self] in
                guard let self, self.channel === channel, self.interruptionNumber == current else { return }
                self.handle(note)
            }
            return
        }
        switch note.name {
        case AVAudioSession.interruptionNotification:
            recover(resuming: true)
        case AVAudioSession.mediaServicesWereResetNotification:
            // A reset during an interruption leaves recovery to its end.
            recover()
        case AVAudioSession.routeChangeNotification:
            updateRoute()
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            requestRouteCheck(for: Self.reason(raw))
        case .AVAudioEngineConfigurationChange:
            guard let changed = note.object as? AVAudioEngine, changed === engine else { return }
            requestRouteCheck(for: .routeConfigurationChange)
        default: break
        }
    }

    private static func reason(_ raw: UInt?) -> Route.Reason {
        guard let raw, let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return .unknown }
        switch reason {
        case .newDeviceAvailable: return .newDeviceAvailable
        case .oldDeviceUnavailable: return .oldDeviceUnavailable
        case .override: return .override
        case .noSuitableRouteForCategory: return .noSuitableRouteForCategory
        case .routeConfigurationChange: return .routeConfigurationChange
        case .categoryChange: return .categoryChange
        case .wakeFromSleep: return .wakeFromSleep
        default: return .unknown
        }
    }

    private func hardwareRoute(_ engine: AVAudioEngine) -> Route {
        let active = AVAudioSession.sharedInstance().currentRoute
        return Route(input: engine.inputNode.inputFormat(forBus: 0),
                     output: engine.outputNode.outputFormat(forBus: 0),
                     inputs: active.inputs.map(\.uid), outputs: active.outputs.map(\.uid))
    }

    private func requiresRebuild(_ reason: Route.Reason) -> Bool {
        let running = engine?.isRunning == true
        return Route.shouldRebuild(reason: reason, engineRunning: running, previous: runningRoute,
                                   current: running ? engine.map(hardwareRoute) : nil,
                                   ownConfiguration: configuring || .now < quietUntil)
    }

    // Only optional checks debounce device changes and wait for the
    // configuration window. A stopped graph always needs immediate action.
    private func requestRouteCheck(for reason: Route.Reason) {
        guard !interrupted else { return }
        guard engine?.isRunning == true else { return recover() }
        let now = ContinuousClock.now
        var check = reason
        if !requiresRebuild(reason) {
            guard now < quietUntil else { return }
            // Discard startup port changes, but check hardware after settling.
            check = .routeConfigurationChange
        }
        if routeCheck != nil {
            if check.deviceSwitch { pendingRoute = check }
            return
        }
        pendingRoute = check
        let earliest = rebuilds.last.map { $0 + .seconds(1) } ?? now
        let deadline = max(earliest, quietUntil, now + .milliseconds(150))
        routeCheck = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled, let self, let reason = self.pendingRoute else { return }
            self.pendingRoute = nil
            self.routeCheck = nil
            if self.requiresRebuild(reason) { self.recover() }
        }
    }

    // Interruption end, media reset, a new speaker rate and a stopped
    // engine all preempt any optional check. A reset or rate change during
    // an interruption is covered by the mandatory rebuild at its end.
    private func recover(resuming: Bool = false) {
        guard channel != nil, resuming || !interrupted else { return }
        cancelRouteCheck()
        // A driver that keeps stopping even fresh graphs must not run
        // an unending rebuild loop. Fail through normal call cleanup.
        let now = ContinuousClock.now
        rebuilds.removeAll { now - $0 >= .seconds(10) }
        guard rebuilds.count < 6 else {
            onFailure?("Call audio kept stopping. Check the microphone and audio output.")
            return
        }
        rebuilds.append(now)
        do {
            try prepare()
            guard engine != nil else { return } // Interrupted again during startup.
            if resuming { interrupted = false }
            if !pendingPlayback.isEmpty, let player {
                schedule(pendingPlayback, on: player)
                pendingPlayback.removeAll()
            }
        } catch {
            onFailure?("Couldn't resume call audio. Check the microphone and audio output.")
        }
    }
}
