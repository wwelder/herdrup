import XCTest
@testable import HerdrKit

final class FinishedRepliesTests: XCTestCase {
    // Turn n of a conversation: its entries at machine time n·10 + 1…3, its turn end numbered n·3.
    private func user(_ id: String, _ ts: UInt64 = 1) -> TranscriptEntry {
        TranscriptEntry(id: id, tsMs: ts, kind: .user(text: "go", author: .owner))
    }
    private func reply(_ id: String, _ text: String, final: Bool = true, _ ts: UInt64 = 1) -> TranscriptEntry {
        TranscriptEntry(id: id, tsMs: ts, kind: .reply(text: text, final: final))
    }
    private func end(_ id: String, seq: UInt64, _ status: TranscriptTurnEndStatus = .done, _ ts: UInt64 = 1) -> TranscriptEntry {
        TranscriptEntry(id: id, tsMs: ts, kind: .turnEnd(status: status, error: nil), seq: seq)
    }
    private func page(_ entries: [TranscriptEntry], after: String, session: String = "s1",
                      resent: [String]? = nil) -> AgentTranscriptPage {
        AgentTranscriptPage(sessionID: session, entries: entries, after: after, resent: resent)
    }
    private func turns(_ range: ClosedRange<Int>, _ prefix: String = "", seqFrom: Int = 0) -> [TranscriptEntry] {
        range.flatMap { n -> [TranscriptEntry] in
            let ts = UInt64(n * 10)
            return [user("\(prefix)u\(n)", ts + 1), reply("\(prefix)a\(n)", "\(prefix)Reply \(n).", ts + 2),
                    end("\(prefix)e\(n)", seq: UInt64(seqFrom + n * 3), .done, ts + 3)]
        }
    }

    /// Only turns that end after the first contact are read, each once, all of them however many
    /// ended between two fetches, and a turn under way at the first contact is read when it ends.
    func testEveryTurnThatEndsAfterTheStartIsReadOnce() {
        var replies = FinishedReplies()
        let first = turns(0...0) + [user("u1", 11), reply("a1", "Under way.", 12)]
        XCTAssertFalse(replies.needsOlder(first, session: "s1"))
        XCTAssertEqual(replies.start(first, session: "s1", after: "c1"), [])
        XCTAssertEqual(replies.after, "c1")
        let next = page([end("e1", seq: 3, .done, 13)] + turns(2...6)
                        + [user("u7", 71), reply("a7", "Stopped.", 72), end("e7", seq: 21, .aborted, 73),
                           user("u8", 81), reply("m8", "Only an update", final: false, 82), end("e8", seq: 24, .done, 83)],
                        after: "c2")
        XCTAssertEqual(replies.next(next), ["Under way.", "Reply 2.", "Reply 3.", "Reply 4.", "Reply 5.", "Reply 6."])
        XCTAssertEqual(replies.after, "c2")
        // Re-sent from before the cursor, or the same turn end again: nothing new.
        XCTAssertEqual(replies.next(page([user("u0"), reply("a0", "Before, edited."), end("e0", seq: 0 + 0)] + [end("e6", seq: 18)],
                                         after: "c3", resent: ["u0", "a0", "e0"])), [])
    }

    /// The first contact lands inside a long turn: it pages back to the newest turn end, and the
    /// turn under way is read when it ends.
    func testAFirstContactInsideALongTurnPagesBackToTheNewestTurnEnd() {
        var replies = FinishedReplies()
        let tail = [user("u2", 21), reply("m2", "Working", final: false, 22)]
        XCTAssertTrue(replies.needsOlder(tail, session: "s1"))
        XCTAssertFalse(replies.needsOlder(turns(1...1) + tail, session: "s1"))
        XCTAssertEqual(replies.start(turns(1...1) + tail, session: "s1", after: "c2"), [])
        XCTAssertEqual(replies.next(page([reply("a2", "Finished.", 24), end("e2", seq: 6, .done, 25)], after: "c3")),
                       ["Finished."])
    }

    /// agy re-sends a reply as final once a trailing tool ends, with a new turn end: it is read
    /// then, once.
    func testAReplyMadeFinalLaterIsReadWithItsNewTurnEnd() {
        var replies = FinishedReplies()
        _ = replies.start([], session: "s1", after: "c0")
        XCTAssertEqual(replies.next(page([user("u1"), reply("a1", "Done.", final: false), end("e1", seq: 3)], after: "c1")), [])
        XCTAssertEqual(replies.next(page([reply("a1", "Done."), end("e1b", seq: 4)], after: "c2", resent: ["a1"])), ["Done."])
        XCTAssertEqual(replies.next(page([end("e1c", seq: 5)], after: "c3")), [], "read once")
    }

    /// A restart reads every turn that ended after the last one taken, however far back that is
    /// (no page cap), and none twice.
    func testARestartReadsEverythingAfterTheLastTurnEndTaken() {
        var replies = FinishedReplies()
        _ = replies.start(turns(1...3), session: "s1", after: "c3")
        // 300 turns ended while the cursor was lost: the newest pages do not reach turn 3.
        XCTAssertTrue(replies.needsOlder(Array(turns(4...303).suffix(60)), session: "s1"))
        let all = turns(1...303)
        XCTAssertFalse(replies.needsOlder(all, session: "s1"))
        XCTAssertEqual(replies.start(all, session: "s1", after: "c303"), (4...303).map { "Reply \($0)." })
        XCTAssertEqual(replies.start(all, session: "s1", after: "c303"), [], "read once")
        XCTAssertEqual(replies.next(page(turns(304...304), after: "c304")), ["Reply 304."])
    }

    /// An earlier turn that settles after a later one was read (agy: its background command
    /// finished) keeps its lower number: its answer came before the later turn, and is not read.
    func testAnEarlierTurnSettlingAfterALaterOneIsNotReadLate() {
        var replies = FinishedReplies()
        _ = replies.start(turns(0...0), session: "s1", after: "c0")
        let earlier = [user("u1", 11), reply("a1", "Started a build.", 12)]
        XCTAssertEqual(replies.next(page(earlier + turns(2...2), after: "c2")), ["Reply 2."])
        // The cursor expired; the reload holds turn 1's end, numbered by its answer (3 < 6).
        XCTAssertEqual(replies.start(turns(0...0) + earlier + [end("e1", seq: 3, .done, 13)] + turns(2...2),
                                     session: "s1", after: "c3"), [])
    }

    /// A conversation known before any turn ended (a prompt-only first contact) reads its first
    /// answer after a restart: it was numbered after the boundary, which is the start.
    func testAPromptOnlyFirstContactReadsItsFirstAnswerAfterARestart() {
        var replies = FinishedReplies()
        XCTAssertEqual(replies.start([user("u1", 11)], session: "s1", after: "c0"), [])
        // The cursor expired; the restart finds the first turn ended meanwhile.
        XCTAssertTrue(replies.needsOlder(turns(1...1), session: "s1"), "back to its start, where it is")
        XCTAssertEqual(replies.start(turns(1...1), session: "s1", after: "c1"), ["Reply 1."])
    }

    /// A rewind keeps nothing old new and loses nothing new: the turns that end after it are
    /// numbered after everything before, with or without turn ends left in the history.
    func testARewindReadsOnlyTheTurnsThatEndAfterIt() {
        var replies = FinishedReplies()
        _ = replies.start(turns(1...3), session: "s1", after: "c3")
        XCTAssertEqual(replies.start(turns(1...2), session: "s1", after: "c2"), [], "rewound to turn 2")
        XCTAssertEqual(replies.start(turns(1...2) + turns(4...4, "r", seqFrom: 30), session: "s1", after: "c4"),
                       ["rReply 4."])
        // Rewound to the start: no turn end is left, and the next one is still new.
        XCTAssertTrue(replies.needsOlder([user("x1", 51)], session: "s1"))
        XCTAssertEqual(replies.start([user("x1", 51)], session: "s1", after: "c5"), [])
        XCTAssertEqual(replies.next(page([reply("x2", "After the rewind.", 52), end("x3", seq: 60, .done, 53)], after: "c6")),
                       ["After the rewind."])
    }

    /// Another conversation in the pane begun after the first contact is read from its start,
    /// even when it reuses the turn ids and numbers of the one before.
    func testANewConversationIsReadFromItsStart() {
        var replies = FinishedReplies()
        _ = replies.start(turns(1...2), session: "s1", after: "c2")
        XCTAssertNil(replies.next(page([user("u1", 31)], after: "x1", session: "s2")))
        let later = turns(3...4).map { TranscriptEntry(id: String($0.id.dropLast()) + "\(Int(String($0.id.last!))! - 2)",
                                                      tsMs: $0.tsMs, kind: $0.kind, seq: $0.seq == 0 ? 0 : $0.seq - 6) }
        XCTAssertTrue(replies.needsOlder(Array(later.suffix(3)), session: "s2"), "back to its start")
        XCTAssertEqual(replies.start(later, session: "s2", after: "x2"), ["Reply 3.", "Reply 4."])
        XCTAssertEqual(replies.next(page(turns(5...5), after: "x3", session: "s2")), ["Reply 5."])
    }

    /// An older conversation resumed in the pane is not read again: only what ends in it after
    /// the first contact.
    func testAnOldConversationResumedInThePaneIsNotReadAgain() {
        var replies = FinishedReplies()
        _ = replies.start(turns(50...51), session: "s1", after: "c51")
        let old = turns(1...30, "o")
        XCTAssertTrue(replies.needsOlder([], session: "old"))
        XCTAssertFalse(replies.needsOlder(Array(old.suffix(3)), session: "old"))
        XCTAssertEqual(replies.start(Array(old.suffix(3)), session: "old", after: "o30"), [])
        XCTAssertEqual(replies.next(page(turns(52...52, "o"), after: "o52", session: "old")), ["oReply 52."])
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
        XCTAssertNil(replies.next(page([user("bu4", 41)], after: "b1", session: "B")))
        XCTAssertEqual(replies.start(turns(4...4, "b"), session: "B", after: "b1"), ["bReply 4."])
        XCTAssertNil(replies.next(page(turns(5...5), after: "a5", session: "A")))
        XCTAssertFalse(replies.needsOlder(turns(1...3) + turns(5...5), session: "A"))
        XCTAssertEqual(replies.start(turns(1...3) + turns(5...5), session: "A", after: "a5"), ["Reply 5."])
    }

    /// An older herdr numbers no turn end: what its `after` pages bring is read once, and a
    /// restart reads nothing old.
    func testAnOlderHerdrIsReadLiveOnly() {
        var replies = FinishedReplies()
        let unnumbered = [user("u1"), reply("a1", "One."), end("e1", seq: 0)]
        XCTAssertFalse(replies.needsOlder(unnumbered, session: "s1"))
        XCTAssertEqual(replies.start(unnumbered, session: "s1", after: "c1"), [])
        XCTAssertEqual(replies.next(page([user("u2"), reply("a2", "Two."), end("e2", seq: 0)], after: "c2")), ["Two."])
        XCTAssertEqual(replies.start(unnumbered + [user("u2"), reply("a2", "Two."), end("e2", seq: 0)],
                                     session: "s1", after: "c2"), [])
    }
}
