import Testing
@testable import SwiftTerm

/// herdr: what an embedder needs to follow a program's reprint of its transcript: the wipe that
/// starts it, before anything is gone, and the batch end the program wrote.
final class ReprintEventTests {
    private final class Events: TerminalDelegate {
        var seen: [String] = []
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
        func scrollbackWillErase(source: Terminal) { seen.append("erase \(source.buffer.lines.count - source.rows)") }
        func synchronizedOutputReset(source: Terminal) { seen.append("reset") }
        func synchronizedOutputChanged(source: Terminal, active: Bool) { seen.append(active ? "on" : "off") }
    }

    private func make() -> (Terminal, Events) {
        let events = Events()
        let terminal = Terminal(delegate: events, options: TerminalOptions(cols: 20, rows: 4, scrollback: 100))
        return (terminal, events)
    }

    @Test func testTheWipeIsReportedWithItsScrollbackStillThere() {
        let (terminal, events) = make()
        for row in 0..<10 { terminal.feed(text: "row \(row)\r\n") }
        terminal.feed(text: "\u{1b}[2J\u{1b}[H")
        #expect(events.seen.isEmpty, "only the scrollback's erase counts")
        terminal.feed(text: "\u{1b}[3J")
        #expect(events.seen == ["erase 7"])
        #expect(terminal.buffer.lines.count == terminal.rows)
    }

    @Test func testTheProgramsOwnBatchEndIsReportedAlsoWhenNoneIsActive() {
        let (terminal, events) = make()
        terminal.feed(text: "\u{1b}[?2026h")
        #expect(events.seen == ["on"])
        terminal.feed(text: "\u{1b}[?25;2026l")
        #expect(events.seen == ["on", "off", "reset"])
        // As after the terminal's own timeout: nothing is active any more.
        terminal.feed(text: "\u{1b}[?2026l")
        #expect(events.seen == ["on", "off", "reset", "reset"])
    }
}
