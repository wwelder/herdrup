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
    private func turns(_ range: ClosedRange<Int>, _ prefix: String = "") -> [TranscriptEntry] {
        range.flatMap { [user("\(prefix)u\($0)"), reply("\(prefix)a\($0)", "\(prefix)Reply \($0)."), end("\(prefix)e\($0)")] }
    }

    /// Only what herdr appends after the first contact is read, each finished turn once, all of
    /// them however many ended between two fetches, and a turn under way at a page's end is read
    /// when it ends on the next.
    func testEveryTurnThatEndsAfterTheStartIsReadOnce() {
        var replies = FinishedReplies()
        XCTAssertEqual(replies.start([user("u0"), reply("a0", "Before."), end("e0"),
                                      user("u1"), reply("a1", "Under way.")], session: "s1", after: "c1"), [])
        XCTAssertEqual(replies.after, "c1")
        let next = page([end("e1")] + turns(2...6)
                        + [user("u7"), reply("a7", "Stopped."), end("e7", .aborted),
                           user("u8"), reply("m8", "Only an update", final: false), end("e8")], after: "c2")
        XCTAssertEqual(replies.next(next), ["Under way.", "Reply 2.", "Reply 3.", "Reply 4.", "Reply 5.", "Reply 6."])
        XCTAssertEqual(replies.after, "c2")
        // Re-sent from before the cursor, or the same turn end again: nothing new.
        XCTAssertEqual(replies.next(page([user("u0"), reply("a0", "Before, edited."), end("e0"), end("e6")],
                                         after: "c3", resent: ["u0", "a0", "e0"])), [])
    }

    /// agy re-sends a reply as final once a trailing tool ends, with a new turn end: it is read
    /// then, once.
    func testAReplyMadeFinalLaterIsReadWithItsNewTurnEnd() {
        var replies = FinishedReplies()
        _ = replies.start([], session: "s1", after: "c0")
        XCTAssertEqual(replies.next(page([user("u1"), reply("a1", "Done.", final: false), end("e1")], after: "c1")), [])
        XCTAssertEqual(replies.next(page([reply("a1", "Done."), end("e1b")], after: "c2", resent: ["a1"])), ["Done."])
        XCTAssertEqual(replies.next(page([end("e1c")], after: "c3")), [], "read once")
    }

    /// A restart in the same conversation reads what ended after the last turn end seen, reaching
    /// back past one page for it, and nothing of a history that no longer holds it.
    func testARestartReadsFromTheLastTurnEndSeen() {
        var replies = FinishedReplies()
        _ = replies.start(turns(1...3), session: "s1", after: "c3")
        // 21 turns ended while the cursor was lost: the newest 20 do not hold e3.
        let newest = Array(turns(4...24).suffix(60))
        XCTAssertTrue(replies.needsOlder(newest, session: "s1"))
        let both = turns(1...24)
        XCTAssertFalse(replies.needsOlder(both, session: "s1"))
        XCTAssertEqual(replies.start(both, session: "s1", after: "c24"), (4...24).map { "Reply \($0)." })
        // History rewound (it no longer holds e24): nothing of it is read.
        XCTAssertEqual(replies.start(turns(1...23), session: "s1", after: "c23"), [])
        XCTAssertEqual(replies.next(page(turns(25...25), after: "c25")), ["Reply 25."])
    }

    /// Another conversation in the pane is read from its start, even when it reuses the turn
    /// ids of the one before (herdr falls back to step indexes).
    func testANewConversationIsReadFromItsStart() {
        var replies = FinishedReplies()
        _ = replies.start(turns(1...2), session: "s1", after: "c2")
        XCTAssertNil(replies.next(page([user("u1")], after: "x1", session: "s2")))
        XCTAssertTrue(replies.needsOlder(turns(1...1), session: "s2"), "back to its start")
        XCTAssertEqual(replies.start(turns(1...2), session: "s2", after: "x2"), ["Reply 1.", "Reply 2."])
        XCTAssertEqual(replies.next(page(turns(3...3), after: "x3", session: "s2")), ["Reply 3."])
    }

    /// An agent that had no transcript when the speaker began: all its turns are new, paged
    /// back to its start.
    func testAFreshAgentsFirstTurnsAreRead() {
        var replies = FinishedReplies()
        XCTAssertFalse(replies.needsOlder(turns(1...1), session: "s1"))
        XCTAssertTrue(replies.needsOlder(turns(2...21), session: "s1", freshAgent: true))
        XCTAssertEqual(replies.start(turns(1...21), session: "s1", after: "c21", freshAgent: true),
                       (1...21).map { "Reply \($0)." })
    }

    /// A pane that goes back to a conversation it showed before reads on from where it was.
    func testAConversationFollowedBeforeReadsOnFromWhereItWas() {
        var replies = FinishedReplies()
        _ = replies.start(turns(1...3), session: "A", after: "a3")
        XCTAssertNil(replies.next(page([user("u1")], after: "b1", session: "B")))
        XCTAssertEqual(replies.start(turns(1...1, "b"), session: "B", after: "b1"), ["bReply 1."])
        XCTAssertNil(replies.next(page(turns(4...4), after: "a4", session: "A")))
        XCTAssertFalse(replies.needsOlder(turns(1...4), session: "A"))
        XCTAssertEqual(replies.start(turns(1...4), session: "A", after: "a4"), ["Reply 4."])
    }

    /// A rewound history moves where reading starts to its own last turn end, so the next turn
    /// is read; and a rewind that brings back older turns reads none of them.
    func testARewindNeitherSkipsTheNextTurnNorReplaysOlderOnes() {
        var replies = FinishedReplies()
        _ = replies.start(turns(1...3), session: "s1", after: "c3")
        XCTAssertEqual(replies.start(turns(1...2), session: "s1", after: "c2"), [])
        XCTAssertEqual(replies.start(turns(1...2) + turns(4...4), session: "s1", after: "c4"), ["Reply 4."])

        var other = FinishedReplies()
        _ = other.start(turns(81...98), session: "s1", after: "c98")
        XCTAssertEqual(other.start(turns(79...96), session: "s1", after: "c96"), [])
    }
}
