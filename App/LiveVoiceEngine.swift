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
    @ObservationIgnored private var recovery: Task<Void, Never>?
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

    private func prepare() throws {
        guard let channel, !interrupted else { return }
        tearDownGraph()
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat,
                                options: [.allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker])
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
        input.installTap(onBus: 0, bufferSize: AVAudioFrameCount(inputFormat.sampleRate / 50),
                         format: inputFormat) { buffer, when in
            tap.append(buffer, at: when, level: inputLevel)
        }
        micWriter = Task.detached {
            for await chunk in audio {
                guard !Task.isCancelled else { return }
                await channel.send(mic: chunk)
            }
        }
        engine.prepare()
        try engine.start()
        updateRoute()
    }

    func useSpeakerRate(_ rate: Int) {
        guard rate != speakerRate, (8_000...96_000).contains(rate) else { return }
        speakerRate = rate
        resume()
    }

    func play(_ bytes: Data) {
        guard !bytes.isEmpty, bytes.count.isMultiple(of: 2),
              let player, engine?.isRunning == true, !interrupted else { return }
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
        channel?.microphone.setInputEnabled(false)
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
        channel?.microphone.setInputEnabled(false)
        channel = nil
        stopObserving()
        tearDownGraph()
        interrupted = false
        speakerRate = 24_000
        route = "Speaker"
        if ownsAudioSession {
            ownsAudioSession = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    private func stopObserving() {
        recovery?.cancel()
        recovery = nil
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
                recovery?.cancel()
                tearDownGraph()
            } else if kind == .ended {
                interrupted = false
                resume()
            }
        case AVAudioSession.mediaServicesWereResetNotification:
            // Discard and rebuild every AV object after a media server restart.
            interrupted = false
            resume()
        default:
            if note.name == .AVAudioEngineConfigurationChange {
                guard let changed = note.object as? AVAudioEngine, changed === engine, !changed.isRunning else { return }
            } else {
                updateRoute()
                // Setting our own category also posts a route notification.
                if let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                   AVAudioSession.RouteChangeReason(rawValue: raw) == .categoryChange { return }
            }
            guard !interrupted else { return }
            // Revoke the old tap immediately, before coalescing route changes.
            channel?.microphone.resetInput()
            recovery?.cancel()
            recovery = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                self?.resume()
            }
        }
    }

    private func resume() {
        guard channel != nil, !interrupted else { return }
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

    init(converter: PCM16k, microphone: VoiceCallMicrophone,
         sink: AsyncStream<VoiceCallMicrophone.Chunk>.Continuation) {
        self.converter = converter
        self.microphone = microphone
        self.sink = sink
        inputID = microphone.resetInput()
    }

    func append(_ buffer: AVAudioPCMBuffer, at when: AVAudioTime, level: VoiceLevelRelay) {
        let start = when.isHostTimeValid ? AVAudioTime.seconds(forHostTime: when.hostTime) : nil
        guard let capture = microphone.capture(inputID: inputID, start: start, count: Int(buffer.frameLength),
                                               sampleRate: buffer.format.sampleRate),
              let audio = allowedAudio(buffer, frames: capture.frames) else { return }
        if capture.generation != generation {
            converter.reset()
            generation = capture.generation
        }
        level.publish(VoiceLevelRelay.rms(of: audio))
        guard let bytes = converter.convert(audio) else { return }
        for chunk in microphone.append(bytes, generation: capture.generation) { sink.yield(chunk) }
    }

    /// Copy only on a boundary. Never feed the discarded prefix to the
    /// resampler, whose filter history can affect subsequent output.
    private func allowedAudio(_ buffer: AVAudioPCMBuffer, frames: Range<Int>) -> AVAudioPCMBuffer? {
        if frames.lowerBound == 0 { return buffer }
        let count = AVAudioFrameCount(frames.count)
        guard let source = buffer.floatChannelData,
              let suffix = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: count),
              let target = suffix.floatChannelData else { return nil }
        suffix.frameLength = count
        let stride = buffer.stride
        let planes = stride == 1 ? Int(buffer.format.channelCount) : 1
        for plane in 0..<planes {
            target[plane].update(from: source[plane].advanced(by: frames.lowerBound * stride),
                                 count: frames.count * stride)
        }
        return suffix
    }
}
