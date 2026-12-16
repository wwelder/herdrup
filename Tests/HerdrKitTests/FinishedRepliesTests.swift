import XCTest
@testable import HerdrKit

final class FinishedRepliesTests: XCTestCase {
    private func user(_ id: String) -> TranscriptEntry {
        TranscriptEntry(id: id, tsMs: 1, kind: .user(text: "go", author: .owner))
    }
    private func reply(_ id: String, _ text: String, final: Bool = true) -> TranscriptEntry {
        TranscriptEntry(id: id, tsMs: 1, kind: .reply(text: text, final: final))
    }
    private func end(_ id: String, _ status: TranscriptTurnEndStatus = .done) -> TranscriptEntry {
        TranscriptEntry(id: id, tsMs: 1, kind: .turnEnd(status: status, error: nil))
    }
    private func page(_ entries: [TranscriptEntry], after: String, session: String = "s1",
                      resent: [String]? = nil) -> AgentTranscriptPage {
        AgentTranscriptPage(sessionID: session, entries: entries, after: after, resent: resent)
    }

    /// Only what herdr appends after the start is read, each finished turn once, all of them
    /// however many ended between two fetches, and a turn under way at a page's end is read
    /// when it ends on the next.
    func testEveryTurnThatEndsAfterTheStartIsReadOnce() {
        var replies = FinishedReplies()
        let newest = page([user("u0"), reply("a0", "Before."), end("e0"),
                           user("u1"), reply("a1", "Under way.")], after: "c1")
        XCTAssertEqual(replies.start(newest, readingAll: false), [])
        XCTAssertEqual(replies.after, "c1")
        let burst = (2...6).flatMap { [user("u\($0)"), reply("a\($0)", "Reply \($0).")] + [end("e\($0)")] }
        let next = page([end("e1"), reply("m2x", "update", final: false)] + burst
                        + [user("u7"), reply("a7", "Stopped."), end("e7", .aborted),
                           user("u8"), reply("m8", "Only an update", final: false), end("e8")], after: "c2")
        XCTAssertEqual(replies.next(next), ["Under way.", "Reply 2.", "Reply 3.", "Reply 4.", "Reply 5.", "Reply 6."])
        XCTAssertEqual(replies.after, "c2")
        // Re-sent from before the cursor, or the same turn end again: nothing new.
        XCTAssertEqual(replies.next(page([reply("a0", "Before, edited."), end("e0"), end("e6")],
                                         after: "c3", resent: ["a0", "e0"])), [])
    }

    /// Another conversation in the same pane starts again; its finished turns are all new.
    func testANewConversationStartsAgainAndReadsItsTurns() {
        var replies = FinishedReplies()
        _ = replies.start(page([user("u0"), reply("a0", "Old."), end("e0")], after: "c1"), readingAll: false)
        XCTAssertNil(replies.next(page([user("n1")], after: "x1", session: "s2")))
        let fresh = page([user("n1"), reply("b1", "New one."), end("f1")], after: "x2", session: "s2")
        XCTAssertEqual(replies.start(fresh, readingAll: true), ["New one."])
        XCTAssertEqual(replies.next(page([user("n2"), reply("b2", "Next."), end("f2")], after: "x3", session: "s2")), ["Next."])
    }
}
