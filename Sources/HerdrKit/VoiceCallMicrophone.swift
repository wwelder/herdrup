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
    private var channelReady = false
    private var inputEnabled = true
    private var generation: UUID?
    private var pending = Data()

    /// Read before converting an input buffer. Nil means drop it at the tap.
    public var captureGeneration: UUID? { lock.withLock { generation } }

    /// Close capture synchronously on the UI thread, even if the channel
    /// actor has not processed the mute request yet.
    public func setInputEnabled(_ enabled: Bool) {
        lock.withLock {
            inputEnabled = enabled
            updateCapture()
        }
    }

    func setChannelReady(_ ready: Bool) {
        lock.withLock {
            channelReady = ready
            updateCapture()
        }
    }

    /// A route change replaces the converter and tap without necessarily
    /// changing mute or attachment. The old input's tail ends with that tap.
    public func resetInput() {
        lock.withLock {
            pending.removeAll(keepingCapacity: true)
            if generation != nil { generation = UUID() }
        }
    }

    private func updateCapture() {
        let enabled = channelReady && inputEnabled
        guard enabled != (generation != nil) else { return }
        pending.removeAll(keepingCapacity: true)
        generation = enabled ? UUID() : nil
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
