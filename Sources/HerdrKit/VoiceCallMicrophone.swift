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
    private var source: (@Sendable (VoiceCaptureSourcePolicy) -> Void)?
    private var inputID = UUID()
    private var generation: UUID?
    private var pending = Data()

    var captureGeneration: UUID? { lock.withLock { generation } }

    var localMuteIntent: Bool { control.withLock { policy.userMuted || policy.interruptionHold } }

    /// Apply the latest decision now and synchronously on every transition.
    /// The callback only writes the input property and must not reenter us.
    public func bindSource(_ apply: @escaping @Sendable (VoiceCaptureSourcePolicy) -> Void) {
        control.withLock {
            source = apply
            apply(policy)
        }
    }

    // Close the queue before silencing the unit and reopen it only after
    // applying the policy. Never hold the tap lock across an audio API call.
    private func update(_ change: (inout VoiceCaptureSourcePolicy) -> Void) {
        control.withLock {
            let previous = policy
            change(&policy)
            guard previous.sourceMuted != policy.sourceMuted else { return }
            if policy.sourceMuted { flush(open: false) }
            source?(policy)
            if !policy.sourceMuted { flush(open: true) }
        }
    }

    private func flush(open: Bool) {
        lock.withLock {
            pending.removeAll(keepingCapacity: true)
            generation = open ? UUID() : nil
        }
    }

    func setMuted(_ value: Bool) { update { $0.userMuted = value } }
    func setHold(_ value: Bool) { update { $0.interruptionHold = value } }
    func setChannelReady(_ ready: Bool) { update { $0.attached = ready } }

    /// Permanent even if End races another state frame or graph rebuild.
    public func endCapture() { update { $0.callActive = false } }

    /// Retire the previous tap, including callbacks that have yet to run.
    @discardableResult
    public func resetInput() -> UUID {
        control.withLock {
            flush(open: false)
            var retired = policy
            retired.callActive = false
            source?(retired)
            source = nil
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
