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

    /// A running input. Only the main actor touches these closures. Each
    /// installed tap captures its own immutable ID and converter.
    private struct Source {
        let bindingID = UUID()
        let mute: @MainActor (Bool) -> Void
        let removeTap: @MainActor () -> Void
        let installTap: @MainActor (UUID) -> Bool
    }

    @MainActor private var source: Source?
    @MainActor private var hasTap = false
    // A node write can synchronously deliver a session notification. A
    // nested policy change or teardown supersedes the outer installation.
    @MainActor private var openingID: UUID?
    private let lock = NSLock()
    private var policy = VoiceCaptureSourcePolicy()
    private var needsSourceUpdate = false
    // The tap ID is also the generation carried through conversion and SSH.
    private var generation: UUID?
    private var pending = Data()

    var captureGeneration: UUID? { lock.withLock { generation } }

    public var interruptionHold: Bool { lock.withLock { policy.interruptionHold } }

    var localMuteIntent: Bool { lock.withLock { policy.userMuted || policy.interruptionHold } }

    /// Bind only after the engine has started with the input physically muted.
    @MainActor public func bindSource(mute: @escaping @MainActor (Bool) -> Void,
                                      removeTap: @escaping @MainActor () -> Void,
                                      installTap: @escaping @MainActor (UUID) -> Bool) {
        resetInput()
        source = Source(mute: mute, removeTap: removeTap, installTap: installTap)
        lock.withLock { needsSourceUpdate = true }
        applyPendingPolicy()
    }

    // The channel actor can revoke a tap immediately, even while the main
    // actor is busy in Core Audio. Never take the PCM lock across node calls.
    private func update(_ change: (inout VoiceCaptureSourcePolicy) -> Void) -> Bool {
        lock.withLock {
            let wasMuted = policy.sourceMuted
            change(&policy)
            guard wasMuted != policy.sourceMuted else { return false }
            closeGate()
            needsSourceUpdate = true
            return true
        }
    }

    // Called under lock. No unbound or off-main path can open the gate.
    private func closeGate() {
        generation = nil
        pending.removeAll(keepingCapacity: true)
    }

    @MainActor private func applyPendingPolicy() {
        guard let source else { return }
        let open: Bool? = lock.withLock {
            guard needsSourceUpdate else { return nil }
            needsSourceUpdate = false
            return !policy.sourceMuted
        }
        guard let open else { return }

        // Even if loss and reattach both happened while the main actor was
        // busy, apply the physical close FIRST. Audio captured while closed
        // can only reach the old tap, whose callbacks are discarded. The new
        // tap is installed while the source is silent and cannot carry earlier
        // audio, including pre-mute buffers after a quick mute/unmute.
        let id = UUID()
        openingID = open ? id : nil
        source.mute(true)
        guard openingID == id else { return }
        if hasTap {
            hasTap = false
            source.removeTap()
        }
        guard openingID == id, source.installTap(id), self.source?.bindingID == source.bindingID else { return }
        hasTap = true
        guard openingID == id else { return }
        // A loss (even followed by reattachment) during installation or
        // unmute requires another fresh tap. Its queued update will retry.
        guard lock.withLock({ !needsSourceUpdate }) else { return }
        source.mute(false)
        guard openingID == id else { return }
        openingID = nil
        let opened = lock.withLock {
            guard !needsSourceUpdate, !policy.sourceMuted else { return false }
            generation = id
            return true
        }
        if !opened { source.mute(true) }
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

    /// Revoke the tap before tearing down the graph. A pending main-actor
    /// task consults the current binding and cannot revive this source.
    @MainActor public func resetInput() {
        lock.withLock {
            closeGate()
            needsSourceUpdate = false
        }
        openingID = nil
        let retired = source
        source = nil
        let remove = hasTap
        hasTap = false
        retired?.mute(true)
        if remove { retired?.removeTap() }
    }

    public func isCapturing(tapID: UUID) -> Bool {
        lock.withLock { generation == tapID }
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
