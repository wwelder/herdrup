import Foundation

/// Follows an agent's reprint of its whole transcript through the raw stream, so the terminal
/// can hold one still picture over it and show only the newest output when it has landed.
///
/// A pane opened (or switched to) at another width makes its agent wipe the scrollback
/// (`ESC[3J`) and print every line again from the first: agy ~0.5 s after the resize, Claude Code
/// at once. The end is read from the bytes, not from the emulator: SwiftTerm ends a synchronized
/// batch by itself after 1 s, in the middle of a long reprint or on a slow link.
public struct TerminalReprint: Sendable {
    /// How long after the pane was shown or resized a wipe counts as such a reprint. A wipe
    /// outside it (a shell's `clear`) shows at once.
    public static let window: TimeInterval = 10
    /// Output outside a synchronized batch that stops for this long has ended the reprint.
    public static let quiet: TimeInterval = 0.25
    /// The longest a reprint counts as running, whatever it still prints.
    public static let ceiling: TimeInterval = 6

    /// Times are seconds on any one monotonic clock.
    private var openedAt: TimeInterval?
    private var startedAt: TimeInterval?
    private var lastDataAt: TimeInterval = 0
    /// Since when the output is inside a DEC 2026 batch, as the bytes say.
    private var batchAt: TimeInterval?
    /// Where the bytes read so far stand: a sequence can be split across two chunks.
    private enum Scan { case text, escape, sequence }
    private var scan = Scan.text
    /// The sequence's parameters as SwiftTerm reads them: numbers, whatever their zeros, apart
    /// by `;` or `:`, however many. Only what is asked of them is kept.
    private struct Parameters {
        var isPrivate = false, isPlain = true
        var current = 0
        var first: Int?
        var names2026 = false

        mutating func add(_ byte: UInt8) {
            switch byte {
            case 0x30...0x39: current = min(current * 10 + Int(byte - 0x30), 1_000_000)
            case 0x3A, 0x3B: close()
            default:
                isPlain = false
                isPrivate = byte == UInt8(ascii: "?")
            }
        }

        mutating func close() {
            if first == nil { first = current }
            if current == 2026 { names2026 = true }
            current = 0
        }
    }
    private var parameters = Parameters()

    public enum Change: Sendable, Equatable { case began, ended }

    public init() {}

    /// The pane was shown, or its grid changed: a wipe soon after is a reprint.
    public mutating func opened(at now: TimeInterval) { openedAt = now }

    /// A keyframe replaced the screen: whatever was being printed is in it.
    public mutating func reset() {
        startedAt = nil
        batchAt = nil
        scan = .text
        parameters = Parameters()
    }

    public func isRunning(at now: TimeInterval) -> Bool { runsFor(at: now) != nil }

    /// How long it goes on counting as running if no more output comes; nil when it is over.
    public func runsFor(at now: TimeInterval) -> TimeInterval? {
        guard let startedAt else { return nil }
        let ceiling = startedAt + Self.ceiling
        let end = batchAt == nil ? min(ceiling, lastDataAt + Self.quiet) : ceiling
        return end > now ? end - now : nil
    }

    /// Reads one chunk, before it is fed. `.began`: a reprint starts in it (also one that ends
    /// in the same chunk: that lands in one step, and needs no picture held past it).
    public mutating func read(_ data: Data, at now: TimeInterval) -> Change? {
        // Nothing went on long enough: what comes now is not part of the last reprint.
        if startedAt != nil, !isRunning(at: now) { startedAt = nil }
        // A batch whose end never came.
        if let batchAt, now - batchAt >= Self.ceiling { self.batchAt = nil }
        lastDataAt = now
        var change: Change?
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for byte in bytes {
                switch (scan, byte) {
                case (_, 0x1B):
                    scan = .escape
                case (.text, _):
                    break
                case (.escape, 0x5B):   // [
                    scan = .sequence
                    parameters = Parameters()
                case (.sequence, 0x20...0x3F):
                    parameters.add(byte)
                case (.sequence, 0x40...0x7E):
                    scan = .text
                    parameters.close()
                    switch finished(byte, at: now) {
                    case .began?: change = .began
                    case .ended? where change == nil: change = .ended
                    default: break
                    }
                default:
                    scan = .text
                }
            }
        }
        return change
    }

    /// One whole control sequence, `parameters` and its final byte.
    private mutating func finished(_ final: UInt8, at now: TimeInterval) -> Change? {
        switch final {
        case UInt8(ascii: "h") where parameters.isPrivate && parameters.names2026:
            batchAt = now
        case UInt8(ascii: "l") where parameters.isPrivate && parameters.names2026:
            batchAt = nil
            guard startedAt != nil else { return nil }
            startedAt = nil
            return .ended
        case UInt8(ascii: "J") where parameters.isPlain && parameters.first == 3:
            guard startedAt == nil, let openedAt, now - openedAt < Self.window else { return nil }
            startedAt = now
            return .began
        default:
            break
        }
        return nil
    }
}
