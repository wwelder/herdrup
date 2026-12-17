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
    private func turns(_ range: ClosedRange<Int>, _ prefix: String = "", seqFrom: Int = 0, tsFrom: Int = 0) -> [TranscriptEntry] {
        range.flatMap { n -> [TranscriptEntry] in
            let ts = UInt64(tsFrom + n * 10)
            return [user("\(prefix)u\(n)", ts + 1), reply("\(prefix)a\(n)", "\(prefix)Reply \(n).", ts + 2),
                    end("\(prefix)e\(n)", seq: UInt64(seqFrom + n * 3), .done, ts + 3)]
        }
    }
    /// Listening began at machine time `since`: herdr's clock read 5 s later, minus the 5 s listened.
    private func listening(since: UInt64) -> FinishedReplies {
        var replies = FinishedReplies()
        replies.meet(AgentTranscriptPage(entries: [], nowUnixMs: since + 5_000), listenedMs: 5_000)
        return replies
    }

    /// The machine's clock dates where listening began; later pages do not move it.
    func testListeningBeginsAtTheMachinesClockLessTheTimeListened() {
        var replies = FinishedReplies()
        replies.meet(AgentTranscriptPage(entries: [], nowUnixMs: 100_000), listenedMs: 40_000)
        replies.meet(AgentTranscriptPage(entries: [], nowUnixMs: 900_000), listenedMs: 0)
        let history = [user("u1", 50_000), reply("a1", "Before.", 59_000), end("e1", seq: 3, .done, 59_999),
                       user("u2", 60_000), reply("a2", "After.", 60_500), end("e2", seq: 6, .done, 60_001)]
        XCTAssertEqual(replies.start(history, session: "s1", after: "c2"), ["After."])
    }

    /// Only turns that end after listening began are read, each once, all of them however many
    /// ended between two fetches, and a turn under way at the first contact is read when it ends.
    func testEveryTurnThatEndsAfterTheStartIsReadOnce() {
        var replies = listening(since: 5)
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
        XCTAssertEqual(replies.next(page([user("u0"), reply("a0", "Before, edited."), end("e0", seq: 0)] + [end("e6", seq: 18)],
                                         after: "c3", resent: ["u0", "a0", "e0"])), [])
    }

    /// The first contact lands inside a long turn: it pages back to a turn end from before
    /// listening began, and the turn under way is read when it ends.
    func testAFirstContactInsideALongTurnPagesBackToATurnEndFromBefore() {
        var replies = listening(since: 20)
        let tail = [user("u2", 21), reply("m2", "Working", final: false, 22)]
        XCTAssertTrue(replies.needsOlder(tail, session: "s1"))
        XCTAssertFalse(replies.needsOlder(turns(1...1) + tail, session: "s1"))
        XCTAssertEqual(replies.start(turns(1...1) + tail, session: "s1", after: "c2"), [])
        XCTAssertEqual(replies.next(page([reply("a2", "Finished.", 24), end("e2", seq: 6, .done, 25)], after: "c3")),
                       ["Finished."])
    }

    /// The first contact's history fetch fails and the turn under way ends before the retry: the
    /// retry still reads it, as listening began before it ended.
    func testAFailedFirstFetchDoesNotMoveWhereListeningBegan() {
        var replies = listening(since: 20)
        XCTAssertTrue(replies.needsOlder([user("u2", 21), reply("m2", "Working", final: false, 22)], session: "s1"))
        // The older page failed; nothing was started. The retry finds the turn ended.
        replies.meet(AgentTranscriptPage(entries: [], nowUnixMs: 99_000), listenedMs: 1)
        let retry = turns(1...2)
        XCTAssertFalse(replies.needsOlder(retry, session: "s1"))
        XCTAssertEqual(replies.start(retry, session: "s1", after: "c2"), ["Reply 2."])
    }

    /// agy re-sends a reply as final once a trailing tool ends, with a new turn end: it is read
    /// then, once.
    func testAReplyMadeFinalLaterIsReadWithItsNewTurnEnd() {
        var replies = listening(since: 0)
        _ = replies.start([], session: "s1", after: "c0")
        XCTAssertEqual(replies.next(page([user("u1", 11), reply("a1", "Done.", final: false, 12), end("e1", seq: 3, .done, 13)], after: "c1")), [])
        XCTAssertEqual(replies.next(page([reply("a1", "Done.", 12), end("e1b", seq: 4, .done, 14)], after: "c2", resent: ["a1"])), ["Done."])
        XCTAssertEqual(replies.next(page([end("e1c", seq: 5, .done, 15)], after: "c3")), [], "read once")
    }

    /// An answer that was final at a turn end from before listening began is never read, even
    /// when a later turn end of the same turn comes.
    func testALaterTurnEndDoesNotReviveAnAnswerFromBefore() {
        var replies = listening(since: 20)
        XCTAssertEqual(replies.start(turns(1...1), session: "s1", after: "c1"), [])
        XCTAssertEqual(replies.next(page([end("e1b", seq: 4, .done, 25)], after: "c2")), [])
        // Nor one passed at an aborted end.
        XCTAssertEqual(replies.next(page([user("u2", 31), reply("a2", "Half.", 32), end("e2", seq: 6, .aborted, 33),
                                          end("e2b", seq: 7, .done, 34)], after: "c3")), [])
    }

    /// A restart reads every turn that ended after the last one passed, however far back that
    /// is (no page cap), and none twice.
    func testARestartReadsEverythingAfterTheLastTurnEndPassed() {
        var replies = listening(since: 35)
        _ = replies.start(turns(1...3), session: "s1", after: "c3")
        // 300 turns ended while the cursor was lost: the newest pages do not reach turn 3.
        XCTAssertTrue(replies.needsOlder(Array(turns(4...303).suffix(60)), session: "s1"))
        let all = turns(1...303)
        XCTAssertFalse(replies.needsOlder(all, session: "s1"))
        XCTAssertEqual(replies.start(all, session: "s1", after: "c303"), (4...303).map { "Reply \($0)." })
        XCTAssertEqual(replies.start(all, session: "s1", after: "c303"), [], "read once")
        XCTAssertEqual(replies.next(page(turns(304...304), after: "c304")), ["Reply 304."])
    }

    /// A conversation known before any turn ended (a prompt-only first contact) reads its first
    /// answer after a restart.
    func testAPromptOnlyFirstContactReadsItsFirstAnswerAfterARestart() {
        var replies = listening(since: 11)
        XCTAssertEqual(replies.start([user("u1", 11)], session: "s1", after: "c0"), [])
        XCTAssertTrue(replies.needsOlder(turns(1...1), session: "s1"), "back to its start, where it is")
        XCTAssertEqual(replies.start(turns(1...1), session: "s1", after: "c1"), ["Reply 1."])
    }

    /// A rewind replays nothing old and loses nothing new: the turns that end after it are
    /// numbered after everything before, with or without turn ends left in the history.
    func testARewindReadsOnlyTheTurnsThatEndAfterIt() {
        var replies = listening(since: 5)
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

    /// An earlier turn that settles after a later one was read (agy: its background command
    /// finished) keeps its lower number: its answer came before the later turn, and is not read.
    func testAnEarlierTurnSettlingAfterALaterOneIsNotReadLate() {
        var replies = listening(since: 5)
        _ = replies.start(turns(0...0), session: "s1", after: "c0")
        let earlier = [user("u1", 11), reply("a1", "Started a build.", 12)]
        XCTAssertEqual(replies.next(page(earlier + turns(2...2), after: "c2")), ["Reply 2."])
        XCTAssertEqual(replies.start(turns(0...0) + earlier + [end("e1", seq: 3, .done, 40)] + turns(2...2),
                                     session: "s1", after: "c3"), [])
    }

    /// Another conversation in the pane begun after listening began is read from its start, even
    /// when it reuses the turn ids and numbers of the one before.
    func testANewConversationIsReadFromItsStart() {
        var replies = listening(since: 25)
        _ = replies.start(turns(1...2), session: "s1", after: "c2")
        XCTAssertNil(replies.next(page([user("u1", 31)], after: "x1", session: "s2")))
        let fresh = turns(1...2, tsFrom: 30)
        XCTAssertTrue(replies.needsOlder(Array(fresh.suffix(3)), session: "s2"), "back to its start")
        XCTAssertEqual(replies.start(fresh, session: "s2", after: "x2"), ["Reply 1.", "Reply 2."])
        XCTAssertEqual(replies.next(page(turns(3...3, tsFrom: 30), after: "x3", session: "s2")), ["Reply 3."])
    }

    /// An older conversation resumed in the pane is not read again, even when it was active
    /// after the shown one's last entry: only what ends in it after listening began.
    func testAnOldConversationResumedInThePaneIsNotReadAgain() {
        // The shown conversation was last active at 513; listening began at 1000; the old
        // one's turns ended up to 303, and ones at 600-903 (after the shown one's last entry).
        var replies = listening(since: 1_000)
        _ = replies.start(turns(50...51), session: "s1", after: "c51")
        let old = turns(1...90, "o")
        XCTAssertTrue(replies.needsOlder([], session: "old"))
        XCTAssertFalse(replies.needsOlder(Array(old.suffix(3)), session: "old"))
        XCTAssertEqual(replies.start(Array(old.suffix(3)), session: "old", after: "o90"), [])
        XCTAssertEqual(replies.next(page(turns(101...101, "o"), after: "o101", session: "old")), ["oReply 101."])
    }

    /// An agent with no transcript when the speaker began: its turns end after listening began,
    /// so all are read, paged back to its start.
    func testAFreshAgentsFirstTurnsAreRead() {
        var replies = listening(since: 5)
        XCTAssertTrue(replies.needsOlder(turns(2...21), session: "s1"))
        XCTAssertEqual(replies.start(turns(1...21), session: "s1", after: "c21"), (1...21).map { "Reply \($0)." })
    }

    /// A turn end of unknown time (ts 0) counts as from before listening began, and does not stop
    /// the paging back.
    func testATurnEndOfUnknownTimeIsNotNewAndDoesNotStopPaging() {
        var replies = listening(since: 5)
        let unknown = [user("u1", 0), reply("a1", "When?", 0), end("e1", seq: 3, .done, 0)]
        XCTAssertTrue(replies.needsOlder(unknown, session: "s1"))
        XCTAssertEqual(replies.start(unknown + turns(2...2), session: "s1", after: "c2"), ["Reply 2."])
    }

    /// An undated turn end is not new on its own, and sets no baseline that would hide a dated
    /// one before it.
    func testAnUndatedTurnEndHidesNoDatedOneBeforeIt() {
        var replies = listening(since: 1_000)
        let history = [user("u1", 1_050), reply("a1", "Dated.", 1_090), end("e1", seq: 3, .done, 1_100),
                       user("u2", 0), reply("a2", "Undated.", 0), end("e2", seq: 6, .done, 0)]
        XCTAssertEqual(replies.start(history, session: "s1", after: "c2"), ["Dated."])
        XCTAssertEqual(replies.next(page(turns(101...101), after: "c3")), ["Reply 101."], "then by seq")
    }

    /// herdr reads its clock after the request left: the time listened is taken when it was
    /// sent, so a slow answer does not date listening earlier and replay older answers.
    func testListeningIsDatedFromWhenTheRequestWasSent() {
        // Listening began at machine 10 000; sent 100 ms later, stamped 10 100, arrived 2 s later.
        var replies = FinishedReplies()
        replies.meet(AgentTranscriptPage(entries: [], nowUnixMs: 10_100), listenedMs: 100)
        let history = [user("u1", 8_500), reply("a1", "Before.", 8_900), end("e1", seq: 3, .done, 9_000),
                       user("u2", 10_000), reply("a2", "After.", 10_040), end("e2", seq: 6, .done, 10_050)]
        XCTAssertEqual(replies.start(history, session: "s1", after: "c2"), ["After."])
    }

    /// A reply made final after its first turn end (agy: a trailing tool finished), with a later
    /// end, is read even when a restart replays both ends before the later one came live.
    func testAReplyMadeFinalIsReadAfterARestartReplaysBothEnds() {
        var replies = listening(since: 5)
        _ = replies.start([], session: "s1", after: "c0")
        XCTAssertEqual(replies.next(page([user("u1", 11), reply("a1", "Done.", final: false, 12),
                                          end("e3", seq: 3, .done, 13)], after: "c1")), [])
        // The cursor expired; the snapshot holds the reply, now final, and both ends.
        XCTAssertEqual(replies.start([user("u1", 11), reply("a1", "Done.", 12), end("e3", seq: 3, .done, 13),
                                      end("e4", seq: 4, .done, 15)], session: "s1", after: "c2"), ["Done."])
    }

    /// An older herdr without a clock is followed live, fetching nothing older; once a clock
    /// comes (upgraded in place), where listening began is dated from it by the time listened,
    /// and what was read live is not read again.
    func testAClocklessHerdrIsFollowedLiveUntilItHasAClock() {
        var replies = FinishedReplies()
        replies.meet(AgentTranscriptPage(entries: [user("x", 9_000)]), listenedMs: 3_000_000)
        XCTAssertFalse(replies.needsOlder([user("u1", 11)], session: "s1"), "no history from an older herdr")
        XCTAssertEqual(replies.start([user("u1", 11)], session: "s1", after: "c0"), [])
        XCTAssertEqual(replies.next(page([reply("a1", "One.", 12), end("e1", seq: 0, .done, 13)], after: "c1")), ["One."])
        // Upgraded: its clock says 3 000 025 at 3 000 000 ms listened, so listening began at 25.
        replies.meet(AgentTranscriptPage(entries: [], nowUnixMs: 3_000_025), listenedMs: 3_000_000)
        XCTAssertEqual(replies.start([user("u1", 11), reply("a1", "One.", 12), end("e1b", seq: 3, .done, 13)]
                                     + turns(2...3, seqFrom: 10), session: "s1", after: "c3"), ["Reply 3."])
    }

    /// A pane that goes back to a conversation it showed before reads on from where it was.
    func testAConversationFollowedBeforeReadsOnFromWhereItWas() {
        var replies = listening(since: 35)
        _ = replies.start(turns(1...3), session: "A", after: "a3")
        XCTAssertNil(replies.next(page([user("bu4", 41)], after: "b1", session: "B")))
        XCTAssertEqual(replies.start(turns(4...4, "b"), session: "B", after: "b1"), ["bReply 4."])
        XCTAssertNil(replies.next(page(turns(5...5), after: "a5", session: "A")))
        XCTAssertFalse(replies.needsOlder(turns(1...3) + turns(5...5), session: "A"))
        XCTAssertEqual(replies.start(turns(1...3) + turns(5...5), session: "A", after: "a5"), ["Reply 5."])
    }

    /// An older herdr numbers no turn end: what its `after` pages bring is read once, a restart
    /// reads nothing old, and once it numbers them (upgraded in place) the replies already read
    /// are not read again.
    func testAnOlderHerdrIsReadLiveOnlyAndAnUpgradeReplaysNothing() {
        var replies = listening(since: 15)
        let unnumbered = [user("u1", 11), reply("a1", "One.", 12), end("e1", seq: 0, .done, 13)]
        XCTAssertFalse(replies.needsOlder(unnumbered, session: "s1"))
        XCTAssertEqual(replies.start(unnumbered, session: "s1", after: "c1"), [])
        XCTAssertEqual(replies.next(page([user("u2", 21), reply("a2", "Two.", 22), end("e2", seq: 0, .done, 23)], after: "c2")), ["Two."])
        XCTAssertEqual(replies.start(unnumbered + [user("u2", 21), reply("a2", "Two.", 22), end("e2", seq: 0, .done, 23)],
                                     session: "s1", after: "c2"), [])
        // Upgraded: the same history, numbered, plus a turn that ended during the restart.
        XCTAssertEqual(replies.start(turns(1...3), session: "s1", after: "c3"), ["Reply 3."])
    }
}
