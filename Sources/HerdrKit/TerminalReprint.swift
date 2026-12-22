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
    /// Inside a DEC 2026 batch, as the bytes say.
    private var inBatch = false
    /// The previous chunk's last bytes: a sequence can be split across two chunks.
    private var carry: [UInt8] = []

    private static let wipe = Array("\u{1b}[3J".utf8)
    private static let batchBegin = Array("\u{1b}[?2026h".utf8)
    private static let batchEnd = Array("\u{1b}[?2026l".utf8)

    public enum Change: Sendable, Equatable { case began, ended }

    public init() {}

    /// The pane was shown, or its grid changed: a wipe soon after is a reprint.
    public mutating func opened(at now: TimeInterval) { openedAt = now }

    /// A keyframe replaced the screen: whatever was being printed is in it.
    public mutating func reset() {
        startedAt = nil
        inBatch = false
        carry = []
    }

    public func isRunning(at now: TimeInterval) -> Bool {
        guard let startedAt, now - startedAt < Self.ceiling else { return false }
        return inBatch || now - lastDataAt < Self.quiet
    }

    /// Reads one chunk, before it is fed. `.began`: a reprint starts in it (also one that ends
    /// in the same chunk: that lands in one step, and needs no picture held past it).
    public mutating func read(_ data: Data, at now: TimeInterval) -> Change? {
        // Nothing went on long enough: what comes now is not part of the last reprint.
        if startedAt != nil, !isRunning(at: now) { startedAt = nil }
        lastDataAt = now
        let bytes = carry + data
        let fresh = carry.count          // a sequence that ends before this was read already
        var change: Change?
        var index = 0
        while let escape = bytes[index...].firstIndex(of: 0x1B) {
            let rest = bytes[escape...]
            func isNew(_ sequence: [UInt8]) -> Bool {
                escape + sequence.count > fresh && rest.starts(with: sequence)
            }
            if isNew(Self.batchBegin) {
                inBatch = true
            } else if isNew(Self.batchEnd) {
                inBatch = false
                if startedAt != nil {
                    startedAt = nil
                    if change != .began { change = .ended }
                }
            } else if isNew(Self.wipe), let openedAt, now - openedAt < Self.window {
                if startedAt == nil { change = .began }
                startedAt = startedAt ?? now
            }
            index = escape + 1
        }
        carry = Array(bytes.suffix(Self.batchBegin.count - 1))
        return change
    }
}
