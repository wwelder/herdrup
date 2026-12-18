import Foundation

/// Local intent survives reconnects and interruptions. The host's mute
/// snapshots are acknowledgements and never change this policy.
public struct VoiceCaptureSourcePolicy: Equatable, Sendable {
    var attached = false
    var userMuted = false
    var interruptionHold = false
    var callActive = true

    public var sourceMuted: Bool {
        !(attached && !userMuted && !interruptionHold && callActive)
    }
}

/// Shared by the serial audio tap and the channel actor. Each uninterrupted
/// stretch of attached, unmuted capture has its own generation, unique across
/// calls. Neither audio conversion nor a network write holds this lock.
public final class VoiceCallMicrophone: @unchecked Sendable {
    public struct Chunk: Sendable {
        let bytes: Data
        let generation: UUID
    }

    private let lock = NSLock()
    // Serialize source writes with graph replacement, including when loss
    // is detected on the channel actor. The audio tap only takes "lock".
    private let control = NSLock()
    private var policy = VoiceCaptureSourcePolicy()
    private var source: (@MainActor (VoiceCaptureSourcePolicy) -> Void)?
    private var needsSourceUpdate = false
    private var needsSilence = false
    private var inputID = UUID()
    private var generation: UUID?
    private var pending = Data()

    var captureGeneration: UUID? { lock.withLock { generation } }

    var localMuteIntent: Bool { control.withLock { policy.userMuted || policy.interruptionHold } }

    /// Bind only a running, initially silenced input. Apply the current policy
    /// synchronously, even if attachment changed while the engine started.
    @MainActor public func bindSource(_ apply: @escaping @MainActor (VoiceCaptureSourcePolicy) -> Void) {
        control.withLock {
            source = apply
            apply(policy)
        }
    }

    // Invalidate PCM immediately on the calling actor. A bound input cannot
    // resume capture until the main actor has applied the new policy.
    private func update(_ change: (inout VoiceCaptureSourcePolicy) -> Void) -> Bool {
        control.withLock {
            let wasMuted = policy.sourceMuted
            change(&policy)
            guard wasMuted != policy.sourceMuted else { return false }
            flush(open: source == nil && !policy.sourceMuted)
            guard source != nil else { return false }
            needsSourceUpdate = true
            if policy.sourceMuted { needsSilence = true }
            return true
        }
    }

    // Never enqueue a node or a stale unmute. A loss and reattach can both
    // arrive before this runs. Silence the unit first in that case. Only
    // control is held across source writes, never the audio tap's lock.
    @MainActor private func applyPendingPolicy() {
        control.withLock {
            guard needsSourceUpdate, let source else { return }
            if needsSilence && !policy.sourceMuted {
                var closed = policy
                closed.attached = false
                source(closed)
            }
            source(policy)
            if !policy.sourceMuted { flush(open: true) }
            needsSourceUpdate = false
            needsSilence = false
        }
    }

    private func flush(open: Bool) {
        lock.withLock {
            pending.removeAll(keepingCapacity: true)
            generation = open ? UUID() : nil
        }
    }

    @MainActor func setMuted(_ value: Bool) {
        _ = update { $0.userMuted = value }
        applyPendingPolicy()
    }

    @MainActor func setHold(_ value: Bool) {
        _ = update { $0.interruptionHold = value }
        applyPendingPolicy()
    }

    func setChannelReady(_ ready: Bool) {
        if update({ $0.attached = ready }) {
            Task { @MainActor in applyPendingPolicy() }
        }
    }

    /// Permanent even if End races another state frame or graph rebuild.
    public func endCapture() {
        if update({ $0.callActive = false }) {
            Task { @MainActor in applyPendingPolicy() }
        }
    }

    /// Silence and unbind before teardown. Retire the previous tap, including
    /// callbacks that have yet to run, and invalidate pending source writes.
    @discardableResult
    @MainActor public func resetInput() -> UUID {
        control.withLock {
            flush(open: false)
            var retired = policy
            retired.callActive = false
            source?(retired)
            source = nil
            needsSourceUpdate = false
            needsSilence = false
            return lock.withLock {
                inputID = UUID()
                generation = policy.sourceMuted ? nil : UUID()
                return inputID
            }
        }
    }

    public func captureGeneration(for input: UUID) -> UUID? {
        lock.withLock { input == inputID ? generation : nil }
    }

    /// A transition during conversion discards the whole buffer. Tap sizes
    /// vary, so keep the tail only within this generation (320 samples / 20 ms).
    public func append(_ bytes: Data, generation captured: UUID) -> [Chunk] {
        lock.withLock {
            guard captured == generation else { return [] }
            pending.append(bytes)
            var frames: [Chunk] = []
            while pending.count >= 640 {
                frames.append(Chunk(bytes: Data(pending.prefix(640)), generation: captured))
                pending.removeFirst(640)
            }
            return frames
        }
    }
}
