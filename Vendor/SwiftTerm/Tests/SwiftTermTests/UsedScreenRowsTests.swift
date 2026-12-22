import Testing
@testable import SwiftTerm

/// Where a program's screen ends, which decides how the app rests a short one.
struct UsedScreenRowsTests {
    private final class Host: TerminalDelegate {
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
    }
    private let host = Host()

    private func terminal(_ text: String) -> Terminal {
        let terminal = Terminal(delegate: host, options: TerminalOptions(cols: 20, rows: 10))
        terminal.feed(text: text)
        return terminal
    }

    @Test func endsAtTheLastRowWithTextOrTheCursor() {
        #expect(terminal("").usedScreenRows() == 1)
        #expect(terminal("one\r\ntwo\u{1b}[H").usedScreenRows() == 2)
        #expect(terminal("one\u{1b}[5;1H").usedScreenRows() == 5)
    }

    /// The newest output ends at the last row in use, below whatever has scrolled off.
    @Test func theTailEndsUnderTheHistoryAtTheLastRowInUse() {
        let wiped = terminal((0..<30).map { "row \($0)" }.joined(separator: "\r\n") + "\u{1b}[H\u{1b}[Jprompt")
        #expect(wiped.historyRows == 20)
        #expect(wiped.tailRows == 21)
        wiped.feed(text: "\u{1b}[?1049h\u{1b}[Hfull-screen")
        #expect(wiped.tailRows == 10)
    }

    /// Emoji and combined letters are stored as terminal-local indices, not characters.
    @Test func countsARowOfOnlyEmojiOrCombinedLetters() {
        #expect(terminal("\u{1b}[8;1H🎉\u{1b}[H").usedScreenRows() == 8)
        #expect(terminal("\u{1b}[8;1He\u{301}\u{1b}[H").usedScreenRows() == 8)
        #expect(terminal("\u{1b}[8;1H🎉\u{1b}[H").newestRows(1) == ["🎉"])
    }

    @Test func ignoresCellsRightOfTheScreen() {
        let terminal = Terminal(delegate: host, options: TerminalOptions(cols: 20, rows: 10))
        terminal.preservesScrollbackLayout = true
        terminal.feed(text: (0..<10).map { _ in String(repeating: "x", count: 20) }.joined(separator: "\r\n"))
        terminal.resize(cols: 12, rows: 10)
        terminal.feed(text: "\u{1b}[H\u{1b}[J")
        #expect(terminal.usedScreenRows() == 1)
    }
}
