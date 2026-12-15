import XCTest
@testable import HerdrKit

/// Gram's orchestrator tabs, and the check that keeps a prompt from submitting someone's
/// draft in an agy pane's input box.
final class GramTabsTests: XCTestCase {
    func testTabsKeepTheFileOrderAndDefaultTheAgentToTheName() throws {
        let tabs = try OrchestratorTab.parse(Data("""
        [{"name":"fleet","agent":"orchestrator"},{"name":"safety","machine":"r2"},
         {"name":" "},{"name":"safety","machine":"mini1"}]
        """.utf8))
        XCTAssertEqual(tabs.map(\.name), ["fleet", "safety"], "blank and repeated names are dropped")
        XCTAssertEqual(tabs.map(\.agentName), ["orchestrator", "safety"])
        XCTAssertEqual(tabs.map(\.machine), [nil, "r2"])
        XCTAssertThrowsError(try OrchestratorTab.parse(Data(#"{"name":"fleet"}"#.utf8)))
    }

    private let rule = String(repeating: "─", count: 40)

    /// agy's screen as `herdr agent read --format ansi` gives it (palette colours, CRLF).
    private func herdrScreen(_ box: [String]) -> String {
        (["\u{1B}[0m\u{1B}[38;5;8m  ○\u{1B}[0m Write the brief\r",
          "\u{1B}[0m\u{1B}[38;5;8m\(rule)\u{1B}[0m\r"]
         + box
         + ["\u{1B}[0m\u{1B}[38;5;8m\(rule)\u{1B}[0m\r",
            "\u{1B}[0m\u{1B}[38;5;8mesc to cancel     \u{1B}[0m\u{1B}[38;5;3mauto\u{1B}[0m\u{1B}[2m · Gemini 4 Neon\u{1B}[0m"])
            .joined(separator: "\n")
    }

    func testAnEmptyBoxOrItsGreyHintIsNoDraft() {
        // r2's safety orchestrator while working, 2026-12-15.
        XCTAssertEqual(AgyInputBox.typedText(inScreen: herdrScreen(["\u{1B}[0m\u{1B}[38;5;12m>\u{1B}[0m\r"])), "")
        // A fresh agy in tmux: the hint is bright black (90).
        let hint = "\u{1B}[94m>\u{1B}[39m \u{1B}[90mAuto mode: edits & safe commands auto-approved (shift+tab to cycle)\u{1B}[39m"
        XCTAssertEqual(AgyInputBox.typedText(inScreen: "\(rule)\n\(hint)\n\(rule)\n? for shortcuts"), "")
        XCTAssertEqual(AgyInputBox.typedText(inScreen: herdrScreen(["\u{1B}[0m\u{1B}[38;5;12m>\u{1B}[0m \u{1B}[38;5;8mAuto mode\u{1B}[0m\r"])), "")
    }

    func testTypedTextIsADraftOnOneLineOrSeveral() {
        XCTAssertEqual(AgyInputBox.typedText(inScreen: herdrScreen(["\u{1B}[0m\u{1B}[38;5;12m>\u{1B}[0m hello\r"])), "hello")
        // A draft that wraps: agy keeps the chevron's line and indents the rest.
        XCTAssertEqual(AgyInputBox.typedText(inScreen: herdrScreen([
            "\u{1B}[0m\u{1B}[38;5;12m>\u{1B}[0m\r", "   draft more words\r"])), "draft more words")
        XCTAssertEqual(AgyInputBox.typedText(inScreen: "\(rule)\n\u{1B}[94m>\u{1B}[39m half typed\u{1B}[90m hint\u{1B}[39m\n\(rule)"),
                       "half typed")
    }

    func testTypedLinesThatLookLikeTheBoxAreStillADraft() {
        // A draft holding a divider and a quoted line: agy indents the draft's lines.
        XCTAssertEqual(AgyInputBox.typedText(inScreen: herdrScreen([
            "\u{1B}[0m\u{1B}[38;5;12m>\u{1B}[0m\r", "   \(rule)\r", "   > quoted\r"])), "\(rule)\n   > quoted")
        // Typing on a coloured background is typing, not a grey hint.
        XCTAssertEqual(AgyInputBox.typedText(inScreen: herdrScreen([
            "\u{1B}[0m\u{1B}[38;5;12m>\u{1B}[0m \u{1B}[48;2;1;1;1mtyped\u{1B}[0m\r"])), "typed")
        XCTAssertEqual(AgyInputBox.typedText(inScreen: herdrScreen([
            "\u{1B}[0m\u{1B}[38;5;12m>\u{1B}[0m \u{1B}[48;5;8mtyped\u{1B}[0m\r"])), "typed")
    }

    func testNoBoxOnScreenIsUnknown() {
        XCTAssertNil(AgyInputBox.typedText(inScreen: "  ↑/↓ Navigate · enter Confirm\n> Yes, I trust this folder\n  No, exit"))
        XCTAssertNil(AgyInputBox.typedText(inScreen: ""))
        // The top of a box whose bottom is not on screen is not a box that can be read.
        XCTAssertNil(AgyInputBox.typedText(inScreen: "\(rule)\n> \n   still typing"))
    }
}
