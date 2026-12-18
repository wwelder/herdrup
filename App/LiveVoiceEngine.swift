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
    private(set) var interrupted = false
    private(set) var ownsAudioSession = false
    var onHold: ((Bool) -> Void)?
    var onFailure: ((String) -> Void)?

    @ObservationIgnored private var channel: VoiceCallChannel?
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var player: AVAudioPlayerNode?
    @ObservationIgnored private var micWriter: Task<Void, Never>?
    private typealias Route = VoiceAudioRoute<AVAudioFormat>
    @ObservationIgnored private var runningRoute: Route?
    @ObservationIgnored private var configuring = false
    @ObservationIgnored private var quietUntil = ContinuousClock.now
    @ObservationIgnored private var recovery: Task<Void, Never>?
    @ObservationIgnored private var pendingRoute: Route.Reason?
    @ObservationIgnored private var rebuilds: [ContinuousClock.Instant] = []
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var speakerRate = 24_000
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
        guard let channel, !interrupted else { return }
        configuring = true
        defer {
            configuring = false
            quietUntil = .now + .milliseconds(400)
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
              let converter = PCM16k(from: inputFormat),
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
        let tap = CallInputTap(converter: converter, microphone: channel.microphone, sink: sink)
        // Only an active, attached call without user mute or hold can capture
        // audible input. Delayed callbacks from closed intervals carry silence.
        // Pre-mute speech delivered after a quick unmute is intentional speech
        // captured with the mic open. Generations still discard queued PCM.
        input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(inputFormat.sampleRate / 50),
                         format: inputFormat) { buffer, _ in
            tap.append(buffer, level: inputLevel)
        }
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
        channel.microphone.bindSource { [weak input] policy in
            input?.isVoiceProcessingInputMuted = policy.sourceMuted
        }
        runningRoute = hardwareRoute(engine)
        updateRoute()
    }

    func useSpeakerRate(_ rate: Int) {
        guard rate != speakerRate, (8_000...96_000).contains(rate) else { return }
        speakerRate = rate
        requestRecovery()
    }

    func play(_ bytes: Data) {
        guard !bytes.isEmpty, bytes.count.isMultiple(of: 2),
              let player, engine?.isRunning == true, !interrupted,
              player.outputFormat(forBus: 0).sampleRate == Double(speakerRate) else { return }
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
        interrupted = false
        speakerRate = 24_000
        route = "Speaker"
        if ownsAudioSession {
            ownsAudioSession = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func cancelRecovery() {
        recovery?.cancel()
        recovery = nil
        pendingRoute = nil
    }

    private func stopObserving() {
        cancelRecovery()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
    }

    private func stopCapture() {
        guard let micWriter else { return }
        channel?.microphone.resetInput()
        micWriter.cancel()
        self.micWriter = nil
        engine?.inputNode.removeTap(onBus: 0)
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
        guard channel != nil else { return }
        switch note.name {
        case AVAudioSession.interruptionNotification:
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let kind = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            if kind == .began {
                interrupted = true
                onHold?(true)
                cancelRecovery()
                tearDownGraph()
            } else if kind == .ended, interrupted {
                interrupted = false
                requestRecovery()
            }
        case AVAudioSession.mediaServicesWereResetNotification:
            // A reset during an interruption leaves recovery to its end.
            requestRecovery()
        case AVAudioSession.routeChangeNotification:
            updateRoute()
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            requestRecovery(for: Self.reason(raw))
        case .AVAudioEngineConfigurationChange:
            guard let changed = note.object as? AVAudioEngine, changed === engine else { return }
            requestRecovery(for: .routeConfigurationChange)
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

    // A nil reason is a required rebuild (media reset, interruption end or
    // new host rate). Route events can only request a settled hardware check.
    // Keep a single deadline even under continuous notifications.
    private func requestRecovery(for reason: Route.Reason? = nil) {
        guard channel != nil, !interrupted, !configuring else { return }
        let now = ContinuousClock.now
        var check = reason
        if let reason, !requiresRebuild(reason) {
            // Don't lose a real hardware stop during startup. Check again
            // after our own notifications have settled, without muting.
            guard now < quietUntil else { return }
            // Discard every reason from our own configuration window.
            // Otherwise an earlier availability notification can make a
            // subsequent speaker override look like a user device switch.
            check = .routeConfigurationChange
        }
        if recovery != nil {
            if check == nil || (pendingRoute != nil && check?.deviceSwitch == true) {
                pendingRoute = check
            }
            return
        }
        pendingRoute = check
        let earliest = rebuilds.last.map { $0 + .seconds(1) } ?? now
        let deadline = reason == nil ? earliest : max(earliest, quietUntil, now + .milliseconds(150))
        if deadline <= now { return recover() }
        recovery = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            self?.recover()
        }
    }

    private func recover() {
        let reason = pendingRoute
        pendingRoute = nil
        recovery = nil
        guard channel != nil, !interrupted else { return }
        if let reason, !requiresRebuild(reason) { return }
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
            onHold?(false)
        } catch {
            onFailure?("Couldn't resume call audio. Check the microphone and audio output.")
        }
    }
}

/// Only the serial input tap touches this converter. Reset its resampler
/// history before accepting any samples from a new capture generation.
private final class CallInputTap: @unchecked Sendable {
    private let converter: PCM16k
    private let microphone: VoiceCallMicrophone
    private let sink: AsyncStream<VoiceCallMicrophone.Chunk>.Continuation
    private let inputID: UUID
    private var generation: UUID?

    @MainActor
    init(converter: PCM16k, microphone: VoiceCallMicrophone,
         sink: AsyncStream<VoiceCallMicrophone.Chunk>.Continuation) {
        self.converter = converter
        self.microphone = microphone
        self.sink = sink
        inputID = microphone.resetInput()
    }

    func append(_ buffer: AVAudioPCMBuffer, level: VoiceLevelRelay) {
        guard let current = microphone.captureGeneration(for: inputID) else { return }
        if current != generation {
            converter.reset()
            generation = current
        }
        level.publish(VoiceLevelRelay.rms(of: buffer))
        guard let bytes = converter.convert(buffer) else { return }
        for chunk in microphone.append(bytes, generation: current) { sink.yield(chunk) }
    }
}
