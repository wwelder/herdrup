import Foundation

/// Shared by the serial audio tap and the channel actor. Each uninterrupted
/// stretch of attached, unmuted capture has its own generation, unique across
/// calls. Neither audio conversion nor a network write holds this lock.
public final class VoiceCallMicrophone: @unchecked Sendable {
    public struct Chunk: Sendable {
        let bytes: Data
        let generation: UUID
    }

    private let lock = NSLock()
    private var gate = MicCaptureGate()
    private var pending = Data()

    // DispatchTime and AVAudioTime.hostTime both use Mach absolute time on Apple platforms.
    private var now: TimeInterval { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }

    var captureGeneration: UUID? { lock.withLock { gate.generation } }

    var localMuteIntent: Bool { lock.withLock { gate.localMuteIntent } }

    func setMuted(_ muted: Bool) {
        lock.withLock {
            guard muted != gate.localMuteIntent else { return }
            gate.setMuted(muted, at: now)
            pending.removeAll(keepingCapacity: true)
        }
    }

    func setChannelReady(_ ready: Bool) {
        lock.withLock {
            guard ready != gate.attached else { return }
            gate.setAttached(ready, at: now)
            pending.removeAll(keepingCapacity: true)
        }
    }

    /// Retire the previous tap, including callbacks that have yet to run.
    @discardableResult
    public func resetInput() -> UUID {
        lock.withLock {
            gate.replaceInput(at: now)
            pending.removeAll(keepingCapacity: true)
            return gate.inputID
        }
    }

    public func capture(inputID: UUID, start: TimeInterval?, count: Int, sampleRate: Double)
        -> (frames: Range<Int>, generation: UUID)? {
        lock.withLock {
            guard gate.inputID == inputID, let generation = gate.generation,
                  let frames = gate.allowedFrames(start: start, count: count, sampleRate: sampleRate)
            else { return nil }
            return (frames, generation)
        }
    }

    /// A transition during conversion discards the whole buffer. Tap sizes
    /// vary, so keep the tail only within this generation (320 samples / 20 ms).
    public func append(_ bytes: Data, generation captured: UUID) -> [Chunk] {
        lock.withLock {
            guard captured == gate.generation else { return [] }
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
