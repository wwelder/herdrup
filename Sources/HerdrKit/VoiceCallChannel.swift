import Citadel
import Foundation
import NIOCore

/// One call, possibly several SSH links. Only a current link that sent a state
/// frame can take mic audio. A new link never inherits buffered speech.
public actor VoiceCallChannel {
    public enum Event: Equatable, Sendable {
        case state(VoiceCallState)
        case audio(Data)
        case ended(String?)
    }

    public nonisolated let events: AsyncStream<Event>
    public nonisolated let microphone = VoiceCallMicrophone()
    private let output: AsyncStream<Event>.Continuation
    private let callID: String
    private let client: String
    enum LinkPath: Sendable { case shared, dedicated }
    private let openLink: @Sendable (LinkPath) async throws -> RequestChannelLink
    private let stop: @Sendable () async throws -> Void
    private let timings: Timings

    struct Timings: Sendable {
        var channelOpen: Duration = .seconds(3)
        var ping: Duration = .seconds(2)
        var silence: Duration = .seconds(6)
        var initialRetry: Duration = .milliseconds(500)
        var maximumRetry: Duration = .seconds(2)
        var grace: Duration = .seconds(30)
        var healthyAfter: Duration = .seconds(5)
        var hangupAck: Duration = .seconds(4)
    }

    private enum Outbound: Sendable {
        case control(ByteBuffer)
        case mic(VoiceCallMicrophone.Chunk)
    }

    private var stdin: AsyncStream<Outbound>.Continuation?
    private var runner: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var decoder = VoiceCallFrame.Decoder()
    private var generation = 0
    private var path: LinkPath = .shared
    private var retry: Duration
    private var lastState: ContinuousClock.Instant?
    private var stateRunStart: ContinuousClock.Instant?
    private var attached = false
    private var lastMuteSent: (value: Bool, time: ContinuousClock.Instant)?
    private var hangingUp = false
    private var hangupWaiters: [CheckedContinuation<Void, Never>] = []
    private var fallback: Task<Bool, Never>?
    private var ended = false

    init(callID: String, version: String, timings: Timings = Timings(),
         openLink: @escaping @Sendable (LinkPath) async throws -> RequestChannelLink,
         stop: @escaping @Sendable () async throws -> Void) {
        self.callID = callID
        client = "herdrup/" + version
        self.timings = timings
        retry = timings.initialRetry
        self.openLink = openLink
        self.stop = stop
        (events, output) = AsyncStream<Event>.makeStream(bufferingPolicy: .bufferingNewest(32))
    }

    deinit {
        microphone.endCapture()
        stdin?.finish()
        runner?.cancel()
        heartbeat?.cancel()
        deadline?.cancel()
        output.finish()
    }

    func start() {
        guard generation == 0, !ended else { return }
        output.onTermination = { [weak self] _ in
            Task { await self?.finish(nil) }
        }
        startDeadline()
        attach()
    }

    /// The host supplies silence while detached or muted. Drop live samples
    /// under backpressure instead of queuing seconds of stale audio.
    public func send(mic: VoiceCallMicrophone.Chunk) {
        guard attached, !hangingUp, mic.generation == microphone.captureGeneration else { return }
        stdin?.yield(.mic(mic))
    }

    @MainActor public func mute() { setMute(true) }
    @MainActor public func unmute() { setMute(false) }

    @MainActor public func setInterruptionHold(_ held: Bool) {
        microphone.setHold(held)
        Task { await reconcileMute() }
    }

    // Close synchronously with the UI toggle. Never replay a captured
    // Boolean in a task that could run after a later toggle.
    @MainActor private func setMute(_ value: Bool) {
        microphone.setMuted(value)
        Task { await reconcileMute() }
    }

    /// S frames are periodic snapshots with no command sequence number.
    /// Send immediately on attach or a local change. Limit repeated repairs
    /// while the host still reports the opposite state.
    private func reconcileMute(remote: Bool? = nil) {
        guard attached, !ended, !hangingUp else { return }
        let intent = microphone.localMuteIntent
        let now = ContinuousClock.now
        if let sent = lastMuteSent, sent.value == intent {
            guard let remote, remote != intent, now - sent.time >= .milliseconds(500) else { return }
        }
        lastMuteSent = (intent, now)
        control(intent ? "mute" : "unmute")
    }

    /// Give the host time to send its final state. If the link is missing
    /// or dies before the acknowledgement, fall back to the idempotent RPC.
    /// Repeated callers, including one arriving after .ended, share the
    /// original outcome. Local teardown never has to wait for the network.
    @discardableResult
    public func hangup() async -> Bool {
        if !ended, !hangingUp { requestHangup() }
        if !ended {
            await withCheckedContinuation { hangupWaiters.append($0) }
        }
        return await fallback?.value ?? true
    }

    private func requestHangup() {
        hangingUp = true
        microphone.endCapture()
        deadline?.cancel()
        deadline = nil
        guard attached else { return finish("hangup") }
        control("hangup")
        guard !ended else { return }
        heartbeat?.cancel()
        // The sheet and engine can release their last references immediately
        // after End. Keep this actor alive until the acknowledgement or timeout.
        heartbeat = Task {
            do { try await Task.sleep(for: timings.hangupAck) } catch { return }
            finish("hangup")
        }
    }

    private struct Control: Encodable {
        let op: String
        let client: String?
        let t: UInt64?
    }

    private func control(_ op: String, t: UInt64? = nil) {
        let message = Control(op: op, client: op == "hello" ? client : nil, t: t)
        guard let stdin, let data = try? JSONEncoder().encode(message),
              let frame = try? VoiceCallFrame(kind: .control, payload: data) else { return }
        // Unlike PCM a control must not be dropped. Re-apply mute on the
        // next attach, or use the stop RPC for a hangup.
        if case .enqueued = stdin.yield(.control(ByteBuffer(bytes: frame.encoded()))) { return }
        lost(generation)
    }

    private func attach() {
        guard !ended else { return }
        generation += 1
        let current = generation
        let (queue, sink) = AsyncStream<Outbound>.makeStream(bufferingPolicy: .bufferingOldest(30))
        stdin = sink
        // SSH can stall after send(). Keep the generation until the writer
        // actually requests its next buffer. Never buffer untagged PCM.
        let stream = AsyncStream<ByteBuffer>(unfolding: { [microphone] in
            for await item in queue {
                guard !Task.isCancelled else { return nil }
                switch item {
                case .control(let bytes): return bytes
                case .mic(let chunk):
                    guard chunk.generation == microphone.captureGeneration,
                          let frame = try? VoiceCallFrame(kind: .mic, payload: chunk.bytes) else { continue }
                    return ByteBuffer(bytes: frame.encoded())
                }
            }
            return nil
        })
        decoder = VoiceCallFrame.Decoder()
        lastState = nil
        control("hello")
        // The shared attempt just leases an existing slot. A dedicated
        // connection has its own 15 s handshake timeout in makeConnection().
        // Start its exec timer only once that handshake has completed.
        if path == .shared { waitForFirstByte(current) }
        runner = Task { [weak self, openLink, path] in
            do {
                try Task.checkCancellation()
                let link = try await openLink(path)
                if path == .dedicated { await self?.waitForFirstByte(current) }
                try await link.run(stdin: stream) { [weak self] chunk in
                    if case .stdout(let bytes) = chunk {
                        await self?.receive(Data(bytes.readableBytesView), current)
                    }
                }
            } catch {
                // A clean EOF without a terminal state needs the same recovery.
            }
            await self?.lost(current)
        }
    }

    private func waitForFirstByte(_ current: Int) {
        guard current == generation else { return }
        heartbeat = Task { [weak self, timings] in
            do { try await Task.sleep(for: timings.channelOpen) } catch { return }
            await self?.setupExpired(current)
        }
    }

    private func setupExpired(_ current: Int) {
        if lastState == nil { lost(current) }
    }

    private func beginHeartbeat(_ current: Int) {
        heartbeat?.cancel()
        lastState = .now
        heartbeat = Task { [weak self, timings] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: timings.ping) } catch { return }
                await self?.ping(current)
            }
        }
    }

    private func ping(_ current: Int) {
        guard current == generation, !hangingUp, let lastState else { return }
        // S arrives every second even in silence. Half-open TCP may never
        // report EOF, including when moving from Wi-Fi to cellular.
        guard lastState.duration(to: .now) < timings.silence else { return lost(current) }
        control("ping", t: UInt64(Date().timeIntervalSince1970 * 1000))
    }

    private func receive(_ data: Data, _ current: Int) {
        guard current == generation, !ended, !data.isEmpty else { return }
        // Even a partial header proves the exec opened. Don't let a peer
        // trickling partial data extend the state heartbeat.
        if lastState == nil { beginHeartbeat(current) }
        do {
            for frame in try decoder.append(data) {
                switch frame.kind {
                case .audio:
                    if !hangingUp { output.yield(.audio(frame.payload)) }
                case .state:
                    let status = try JSONDecoder().decode(VoiceCallState.self, from: frame.payload)
                    guard status.callID == callID else { return finish("error:wrong call") }
                    if status.state == .ended { return finish(status.reason, hostEnded: true) }
                    guard !hangingUp else { continue }
                    // New v1 phases are live snapshots. Only an explicit
                    // reconnecting state means this attachment was lost.
                    guard status.v == 1, status.state != .reconnecting else {
                        return lost(current)
                    }
                    recordAttachment()
                    reconcileMute(remote: status.muted ?? (status.state == .muted ? true : nil))
                    guard current == generation else { return }
                    microphone.setChannelReady(true)
                    output.yield(.state(status))
                case .pong: break
                case .mic, .control: return finish("error:unexpected voice frame")
                }
            }
        } catch {
            finish("error:invalid voice frame")
        }
    }

    /// One S is enough to talk, but only a sustained sequence of S frames
    /// earns another grace period. A gap of half the heartbeat timeout
    /// already misses several of the host's one-second snapshots.
    private func recordAttachment() {
        let now = ContinuousClock.now
        if !attached {
            attached = true
            lastMuteSent = nil
        }
        if let lastState, now - lastState >= timings.silence / 2 { stateRunStart = nil }
        lastState = now
        guard deadline != nil else { return }
        guard let stateRunStart else {
            stateRunStart = now
            return
        }
        if now - stateRunStart >= timings.healthyAfter {
            deadline?.cancel()
            deadline = nil
            retry = timings.initialRetry
        }
    }

    private func disconnect() {
        microphone.setChannelReady(false)
        generation += 1
        attached = false
        stateRunStart = nil
        stdin?.finish()
        stdin = nil
        heartbeat?.cancel()
        heartbeat = nil
        runner?.cancel()
        runner = nil
    }

    private func lost(_ current: Int) {
        guard current == generation, !ended else { return }
        if hangingUp { return finish("hangup") }
        // Try a fresh connection immediately after the shared attempt or
        // a healthy link. Flapping dedicated links spend the same budget.
        let retryImmediately = deadline == nil || path == .shared
        path = .dedicated
        disconnect()
        if deadline == nil { startDeadline() }
        output.yield(.state(VoiceCallState(v: 1, callID: callID, paneID: nil, agent: nil,
                                         state: .reconnecting, muted: microphone.localMuteIntent, userCaption: nil,
                                         agentCaption: nil, elapsedMs: nil, micRate: nil,
                                         speakerRate: nil, reason: nil)))
        if retryImmediately { return attach() }
        let delay = retry
        retry = min(retry * 2, timings.maximumRetry)
        runner = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.attach()
        }
    }

    /// One host grace window across all attempts, including retry backoff.
    private func startDeadline() {
        deadline = Task { [weak self, timings] in
            do { try await Task.sleep(for: timings.grace) } catch { return }
            await self?.expire()
        }
    }

    private func expire() {
        if !Task.isCancelled, deadline != nil { finish("connection_lost") }
    }

    private func finish(_ reason: String?, hostEnded: Bool = false) {
        guard !ended else { return }
        ended = true
        microphone.endCapture()
        disconnect()
        deadline?.cancel()
        deadline = nil
        // Only an ended state for our call ID confirms termination. This
        // also covers protocol errors while waiting for a hangup ack.
        if !hostEnded {
            fallback = Task { [stop] in
                do { try await stop(); return true }
                catch { return false }
            }
        }
        for waiter in hangupWaiters { waiter.resume() }
        hangupWaiters.removeAll()
        output.yield(.ended(reason))
        output.finish()
    }
}
