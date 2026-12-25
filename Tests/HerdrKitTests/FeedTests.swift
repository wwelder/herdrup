import XCTest
@testable import HerdrKit

/// The feed reads the cards scripts write, and the owner's answers herdr records beside them.
final class FeedTests: XCTestCase {
    private let question = """
    {"title":"Add to the knowledge graph?","body":"## Notes\\nMixture-of-Depths","date":"2026-11-05T09:00:00+08:00",
     "actions":[{"id":"add","label":"Add to KG"},{"id":"skip","label":"Skip","role":"destructive"}],
     "input":"Why?","confirm":"Add it?","expires":"2026-11-06T00:00:00.500Z"}
    """

    func testAQuestionIsPendingUntilAnsweredSettledOrExpired() throws {
        let card = try FeedCards.entry(FeedCardFile(source: "kg", id: "mod", card: question))
        XCTAssertEqual(card.id, "kg/mod")
        XCTAssertEqual(card.title, "Add to the knowledge graph?")
        XCTAssertEqual(card.body, "## Notes\nMixture-of-Depths")
        XCTAssertEqual(card.date, Date(timeIntervalSince1970: 1_793_840_400))
        XCTAssertEqual(card.actions.map(\.id), ["add", "skip"])
        XCTAssertTrue(card.actions[1].isDestructive)
        XCTAssertEqual(card.input, "Why?")
        XCTAssertNotNil(card.expires)
        let before = Date(timeIntervalSince1970: 1_793_908_800)
        XCTAssertTrue(card.isPending(at: before))
        XCTAssertFalse(card.isPending(at: card.expires!), "an expired card asks no more")

        let answered = try FeedCards.entry(FeedCardFile(
            source: "kg", id: "mod", card: question,
            reply: #"{"action":"skip","text":"seen it","at":"2026-11-05T12:00:00Z"}"#))
        XCTAssertFalse(answered.isPending(at: before))
        XCTAssertEqual(answered.replySummary, "Skip · “seen it”")
        XCTAssertEqual(answered.reply?.at, Date(timeIntervalSince1970: 1_793_880_000))

        let settled = try FeedCards.entry(FeedCardFile(
            source: "kg", id: "x", card: #"{"title":"t","actions":[{"id":"a","label":"A"}],"outcome":"Handled on the Mac"}"#))
        XCTAssertFalse(settled.isPending(at: before))
    }

    func testAnUpdateAsksNothingAndFallsBackToItsFileName() throws {
        let card = try FeedCards.entry(FeedCardFile(source: "oura", id: "2026-11-04", card: #"{"body":"Sleep 84"}"#))
        XCTAssertFalse(card.asks)
        XCTAssertFalse(card.isPending())
        XCTAssertEqual(card.title, "2026-11-04")
        XCTAssertNil(card.date)
        XCTAssertNil(card.replySummary)
    }

    func testACardAnAgentAskedNamesTheAgent() throws {
        let asked = try FeedCards.entry(FeedCardFile(
            source: "agents", id: "ask-1",
            card: #"{"title":"Ship it?","input":"","asker":{"session":"work","pane_id":"w1:p2","agent":"jarvis"}}"#))
        XCTAssertEqual(asked.asker, FeedAsker(session: "work", paneID: "w1:p2", agent: "jarvis"))
        // It survives being saved with a starred card.
        let saved = try JSONDecoder().decode(FeedEntry.self, from: JSONEncoder().encode(asked))
        XCTAssertEqual(saved.asker, asked.asker)
        // A pane herdr had no name for.
        let unnamed = try FeedCards.entry(FeedCardFile(
            source: "agents", id: "ask-2", card: #"{"title":"t","asker":{"session":"default","pane_id":"w1:p9"}}"#))
        XCTAssertEqual(unnamed.asker?.agent, "")
        // A script's card has no asker, and an odd one does not cost the card.
        XCTAssertNil(try FeedCards.entry(FeedCardFile(source: "fleet", id: "q", card: #"{"title":"t"}"#)).asker)
        let odd = try FeedCards.entry(FeedCardFile(source: "agents", id: "x", card: #"{"title":"t","asker":"jarvis"}"#))
        XCTAssertEqual(odd.title, "t")
        XCTAssertNil(odd.asker)
    }

    func testACardFromOneOfSeveralMachinesIsNamedByItsMachine() throws {
        let file = FeedCardFile(source: "agents", id: "ask-1", card: #"{"title":"Ship it?"}"#)
        let a = try FeedCards.entry(file, machine: "A")
        let b = try FeedCards.entry(file, machine: "B")
        XCTAssertEqual(a.id, "A|agents/ask-1")
        XCTAssertNotEqual(a.id, b.id)
        XCTAssertEqual(a.machine, "A")
        XCTAssertEqual(a.legacyID, "agents/ask-1")
        XCTAssertEqual(try FeedCards.entry(file).id, "agents/ask-1")
        // A card starred before cards had a machine still decodes.
        let old = #"{"id":"agents/ask-1","source":"agents","cardID":"ask-1","title":"t","body":"","actions":[]}"#
        XCTAssertNil(try JSONDecoder().decode(FeedEntry.self, from: Data(old.utf8)).machine)
    }

    func testSomethingElseIsNotACard() {
        XCTAssertThrowsError(try FeedCards.entry(FeedCardFile(source: "a", id: "b", card: "[1]")))
        XCTAssertThrowsError(try FeedCards.entry(FeedCardFile(source: "a", id: "b", card: nil, error: "too big")))
    }

    func testAnAnsweredCardHandsOverToTheNextWaitingOne() throws {
        let waiting = try ["a", "b", "c"].map { try FeedCards.entry(FeedCardFile(source: "kg", id: $0, card: question)) }
        XCTAssertEqual(FeedCards.next(after: "kg/a", in: waiting)?.cardID, "b")
        XCTAssertEqual(FeedCards.next(after: "kg/c", in: waiting)?.cardID, "a", "after the last, the first")
        XCTAssertEqual(FeedCards.next(after: "kg/x", in: waiting)?.cardID, "a", "a card outside the list: the first")
        XCTAssertNil(FeedCards.next(after: "kg/a", in: [waiting[0]]), "no other card waits")
    }

    func testTheMachinesReadMarksWinExceptWhatThisDeviceHasYetToSend() throws {
        func card(_ id: String, read: Bool?) throws -> FeedEntry {
            try FeedCards.entry(FeedCardFile(source: "kg", id: id, card: #"{"title":"t"}"#, read: read))
        }
        let cards = try [card("there", read: true), card("here", read: false), card("neither", read: false),
                         card("old", read: nil), card("undone", read: true), card("agreed", read: true)]

        // The first time: what was read here goes up, what was read there comes down.
        let first = FeedMarks.settle(read: ["kg/here", "kg/old"], unsent: [:], cards: cards, firstMeeting: true)
        XCTAssertEqual(first.read, ["kg/here", "kg/old", "kg/there", "kg/undone", "kg/agreed"])
        XCTAssertEqual(first.unsent, ["kg/here": true])

        // After that the machine decides: a card marked unread on another device is unread here.
        let later = FeedMarks.settle(read: ["kg/here", "kg/old"], unsent: [:], cards: cards, firstMeeting: false)
        XCTAssertEqual(later.read, ["kg/old", "kg/there", "kg/undone", "kg/agreed"])
        XCTAssertEqual(later.unsent, [:])

        // A change made here stands until its request is acknowledged, also when this listing
        // already agrees: "neither" was marked read and then unread here, the listing is from
        // before the first request landed, and the second still has to go. A change for a
        // card the machine no longer lists is dropped.
        let unsent = FeedMarks.settle(read: ["kg/agreed"],
                                      unsent: ["kg/neither": false, "kg/undone": false, "kg/agreed": true, "kg/gone": true],
                                      cards: cards, firstMeeting: false)
        XCTAssertEqual(unsent.read, ["kg/there", "kg/agreed"])
        XCTAssertEqual(unsent.unsent, ["kg/neither": false, "kg/undone": false, "kg/agreed": true])
    }

    func testAReadMarkFromBeforeMachinesCarriesOverToTheMachinesCard() throws {
        func card(_ id: String) throws -> FeedEntry {
            try FeedCards.entry(FeedCardFile(source: "kg", id: id, card: #"{"title":"t"}"#, read: false), machine: "r2")
        }
        let cards = try [card("old"), card("both"), card("new")]
        XCTAssertEqual(FeedMarks.legacy(read: ["kg/old", "kg/both", "r2|kg/both"], cards: cards), ["r2|kg/old"])

        // Carried over before the machine's marks are settled, it goes up the first time.
        let read = Set(["kg/old", "r2|kg/old"])
        let first = FeedMarks.settle(read: read, unsent: [:], cards: cards, firstMeeting: true)
        XCTAssertEqual(first.unsent, ["r2|kg/old": true])
        XCTAssertTrue(first.read.contains("r2|kg/old"))
    }

    func testAnsweredCardsAreTheLatestAnswerFirstAndKeepTheMachinesMark() throws {
        func file(_ id: String, at: String?) -> FeedCardFile {
            FeedCardFile(source: "kg", id: id, card: question,
                         reply: at.map { #"{"action":"add","at":"\#($0)"}"# }, read: at != nil)
        }
        let cards = try [file("a", at: "2026-11-05T08:00:00Z"), file("open", at: nil),
                         // herdr's own copy, served once the script removed the card.
                         file("b@1793872800", at: "2026-11-05T10:00:00Z")].map { try FeedCards.entry($0) }
        XCTAssertEqual(FeedCards.answered(cards).map(\.cardID), ["b@1793872800", "a"])
        XCTAssertEqual(cards.map(\.read), [true, false, true])
        XCTAssertFalse(cards[2].isPending(), "a kept copy still has its buttons, and its answer")
        let old = try JSONDecoder().decode(FeedCardFile.self, from: Data(#"{"source":"kg","id":"a","card":"{}"}"#.utf8))
        XCTAssertNil(old.read, "a herdr without read marks")
    }

    // MARK: - Receipts: a herdr that keeps an answer until its asker confirms

    /// A kept answer as `feed.list` serves it, in `state` and with `receipt` (JSON or "").
    private func kept(_ state: String, receipt: String = "", wake: String = "") throws -> FeedEntry {
        let json = """
        {"source":"seeding","id":"d-42/1796910498-e566d17c571231fa","read":true,"state":"\(state)",
         "question":{"source":"seeding","id":"d-42","generation":"g-7"},
         "answer":"1796910498-e566d17c571231fa",
         "card":"{\\"title\\":\\"reddit: draft approval\\",\\"actions\\":[{\\"id\\":\\"approve\\",\\"label\\":\\"Approve\\"}],\\"expires\\":\\"2026-12-10T14:00:00Z\\",\\"receipt_generation\\":\\"g-7\\"}",
         "reply":"{\\"action\\":\\"approve\\",\\"answer\\":\\"1796910498-e566d17c571231fa\\",\\"at\\":\\"2026-12-10T13:48:18Z\\",\\"id\\":\\"d-42\\",\\"receipt_generation\\":\\"g-7\\",\\"receipt_required\\":true,\\"source\\":\\"seeding\\",\\"text\\":null}"
         \(receipt.isEmpty ? "" : ",\"receipt\":" + receipt)\(wake.isEmpty ? "" : ",\"wake\":" + wake)}
        """
        return try FeedCards.entry(JSONDecoder().decode(FeedCardFile.self, from: Data(json.utf8)), machine: "r2")
    }

    func testAnAnswerStaysActiveUntilItsAskerSaysDone() throws {
        let long = Date.distantFuture   // past the card's expiry, which no longer matters
        let waiting = try kept("answered_waiting", wake: #"{"status":"pending","attempts":2,"next":"2026-12-10T13:50:00Z","detail":"on-reply exited 1"}"#)
        XCTAssertEqual(waiting.id, "r2|seeding/d-42/1796910498-e566d17c571231fa")
        XCTAssertEqual(waiting.legacyID, "seeding/d-42/1796910498-e566d17c571231fa", "what an overdue push names")
        XCTAssertEqual(waiting.answeredQuestion, "seeding/d-42", "what the question's own push named")
        XCTAssertEqual(waiting.question?.generation, "g-7")
        XCTAssertTrue(waiting.isWaitingForAsker)
        XCTAssertFalse(waiting.isPending(), "the badge counts unanswered cards only")
        XCTAssertEqual(waiting.replySummary, "Approve")
        XCTAssertEqual(waiting.reply?.at, Date(timeIntervalSince1970: 1_796_910_498))
        XCTAssertEqual(waiting.read, true)
        XCTAssertEqual(waiting.wake?.note, "on-reply exited 1")
        XCTAssertNil(try kept("answered_waiting", wake: #"{"status":"woken","attempts":1,"detail":"ok"}"#).wake?.note)

        let overdue = try kept("overdue")
        XCTAssertEqual(overdue.state, .overdue)
        XCTAssertTrue(overdue.isWaitingForAsker)
        XCTAssertFalse(overdue.isPending(at: long))

        let failed = try kept("failed", receipt: #"{"status":"failed","text":"Posting disabled: lane budget is zero","at":"2026-12-10T13:48:19Z","by":"league-judge"}"#)
        XCTAssertTrue(failed.isWaitingForAsker, "the asker may still get it done")
        XCTAssertEqual(failed.receipt?.text, "Posting disabled: lane budget is zero")
        XCTAssertEqual(failed.receipt?.by, "league-judge")
        XCTAssertEqual(failed.receipt?.date, Date(timeIntervalSince1970: 1_796_910_499))

        let done = try kept("done", receipt: #"{"status":"done","text":"Posted","at":"2026-12-10T13:50:00Z","by":"league-judge"}"#)
        XCTAssertEqual(done.state, .done)
        XCTAssertFalse(done.isWaitingForAsker)
        XCTAssertFalse(done.isPending())
        // What the phone keeps between launches has all of it.
        XCTAssertEqual(try JSONDecoder().decode(FeedEntry.self, from: JSONEncoder().encode(failed)), failed)

        for settled in ["legacy_answered", "expired", "informational", "a_state_from_a_newer_herdr"] {
            let card = try kept(settled)
            XCTAssertFalse(card.isWaitingForAsker, settled)
            XCTAssertFalse(card.isPending(), settled)
        }
        XCTAssertEqual(try kept("a_state_from_a_newer_herdr").state, .unknown)
    }

    func testWhatNeedsTheOwnersEyeLeadsTheAnswersThatWait() throws {
        func answer(_ id: String, _ state: FeedState, at: String) throws -> FeedEntry {
            try FeedCards.entry(FeedCardFile(source: "s", id: id, card: #"{"title":"t"}"#,
                                             reply: #"{"action":"a","at":"\#(at)"}"#, read: true, state: state))
        }
        let cards = try [answer("fresh", .answeredWaiting, at: "2026-12-10T13:50:00Z"),
                         answer("done", .done, at: "2026-12-10T13:00:00Z"),
                         answer("late", .overdue, at: "2026-12-10T13:10:00Z"),
                         answer("older", .answeredWaiting, at: "2026-12-10T13:40:00Z"),
                         answer("refused", .failed, at: "2026-12-10T13:45:00Z"),
                         answer("later", .overdue, at: "2026-12-10T13:20:00Z")]
        XCTAssertEqual(FeedCards.waitingForAsker(cards).map(\.cardID), ["refused", "late", "later", "older", "fresh"])
    }

    func testTheMachineSaysWhichCardsWaitForTheOwner() throws {
        func live(_ state: String?, card: String, reply: String? = nil) throws -> FeedEntry {
            try FeedCards.entry(FeedCardFile(
                source: "seeding", id: "d-42", card: card, reply: reply, read: false,
                state: state.map { try! JSONDecoder().decode(FeedState.self, from: Data("\"\($0)\"".utf8)) },
                question: FeedQuestion(id: "d-42", generation: "g-8")))
        }
        let before = Date(timeIntervalSince1970: 1_793_908_800)
        // herdr's word, not the card's shape: a card with neither buttons nor a text field.
        let plain = try live("unanswered", card: #"{"title":"Anything to add?"}"#)
        XCTAssertTrue(plain.isPending())
        XCTAssertNil(plain.answeredQuestion, "a live question is itself, not an answer to one")
        XCTAssertEqual(plain.question?.generation, "g-8")
        // And a question herdr does not count is not one here, whatever its buttons.
        XCTAssertFalse(try live("informational", card: question).isPending(at: before))
        XCTAssertTrue(try live("unanswered", card: question).isPending(at: before))
        XCTAssertFalse(try live("unanswered", card: question).isPending(at: .distantFuture),
                       "expired since the listing")
        var sent = try live("unanswered", card: question)
        sent.reply = FeedReply(action: "add", text: nil, at: before)
        XCTAssertFalse(sent.isPending(at: before), "answered here a moment ago, the listing not yet in")
        XCTAssertFalse(sent.isWaitingForAsker, "until the machine says what became of the answer")

        // An older herdr sends no state: the card and its reply decide, as before.
        let old = try JSONDecoder().decode(FeedCardFile.self, from: Data(#"{"source":"kg","id":"a","card":"{}","read":false}"#.utf8))
        XCTAssertNil(old.state)
        XCTAssertNil(old.question)
        XCTAssertTrue(try live(nil, card: question).isPending(at: before))
        XCTAssertFalse(try live(nil, card: #"{"title":"Anything to add?"}"#).isPending(at: before))
        XCTAssertFalse(try live(nil, card: question, reply: #"{"action":"add"}"#).isWaitingForAsker)
    }

    /// Records the request lines a client sends and answers each with an empty result.
    private final class Recorder: HerdrTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var sent: [[String: Any]] = []
        var params: [[String: Any]] { lock.withLock { sent } }

        func roundTrip(_ requestLine: String) async throws -> String {
            let request = try JSONSerialization.jsonObject(with: Data(requestLine.utf8)) as? [String: Any]
            lock.withLock { sent.append(request?["params"] as? [String: Any] ?? [:]) }
            return #"{"id":"1","result":{}}"#
        }

        func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { $0.finish() }
        }
    }

    func testAnAnswerCarriesTheGenerationItWasShownWithAndNothingNewOtherwise() async throws {
        let recorder = Recorder()
        let client = HerdrClient(transport: recorder)
        _ = try await client.feedAnswer(source: "seeding", id: "d-42", generation: "g-7", action: "approve", text: nil)
        _ = try await client.feedAct(source: "kg", id: "mod", action: nil, text: "later")
        XCTAssertEqual(recorder.params[0] as NSDictionary,
                       ["source": "seeding", "id": "d-42", "generation": "g-7", "action": "approve"])
        XCTAssertEqual(recorder.params[1] as NSDictionary, ["source": "kg", "id": "mod", "text": "later"],
                       "what a herdr from before generations has always been sent")
    }

    /// A card on machine `machine`: a question (`answered` nil), or the answer kept for the
    /// asking `generation` of the question `question`.
    private func asked(_ machine: String, _ id: String, question: String? = nil, generation: String = "g1",
                       answered: String? = nil) throws -> FeedEntry {
        try FeedCards.entry(
            FeedCardFile(source: "s", id: id, card: #"{"title":"t","actions":[{"id":"a","label":"A"}]}"#,
                         reply: answered.map { #"{"action":"a","at":"\#($0)"}"# }, read: answered != nil,
                         state: answered == nil ? .unanswered : .answeredWaiting,
                         question: FeedQuestion(id: question ?? id, generation: generation)),
            machine: machine)
    }

    // What a notification of a herdr with receipts opens: the card of the asking it announced,
    // to answer, whichever machine lists it, as long as one card fits.
    func testANotificationOpensTheOneCardItsAskingIs() throws {
        let first = try asked("A", "q/1111-aa", question: "q", generation: "g1", answered: "2026-12-10T13:00:00Z")
        let second = try asked("A", "q/2222-bb", question: "q", generation: "g2", answered: "2026-12-10T14:00:00Z")
        let waiting = try asked("A", "q", generation: "g3")
        let all = [first, second, waiting]
        // The question while it waits, the answer kept for it afterwards, never the question
        // that has the id now.
        XCTAssertEqual(FeedCards.match("s/q", generation: "g3", in: all), .card(waiting))
        XCTAssertTrue(FeedCards.takesAnswer(waiting, listed: waiting, machineListed: true), "and it takes an answer")
        XCTAssertEqual(FeedCards.match("s/q", generation: "g1", in: all), .card(first))
        XCTAssertEqual(FeedCards.match("s/q/1111-aa", generation: "g1", in: all), .card(first),
                       "an overdue notification names the kept answer")
        // Asked again before any answer, or withdrawn: what the id asks now, if one card does.
        XCTAssertEqual(FeedCards.match("s/q", generation: "g0", in: all), .gone(now: waiting))
        XCTAssertEqual(FeedCards.match("s/gone", generation: "g1", in: all), .gone(now: nil))
        XCTAssertEqual(FeedCards.match("s/q", generation: "g3", in: []), .gone(now: nil), "nothing listed yet")
        // Two machines list that asking under that name: neither.
        let other = try asked("B", "q", generation: "g3")
        XCTAssertEqual(FeedCards.match("s/q", generation: "g3", in: all + [other]), .several)
        XCTAssertEqual(FeedCards.match("s/q", generation: "g3", in: [other]), .card(other))
        // `B|s/q` is a source `B|s`, not machine B's card.
        XCTAssertEqual(FeedCards.match("B|s/q", generation: "g3", in: [other]), .gone(now: nil))
    }

    // `feed_machine` names the herdr by its install id; the phone knows its machines by ids of
    // its own, and learns their install ids as it reads them.
    func testANotificationThatNamesItsMachineOpensThatMachinesCard() throws {
        let a = try asked("A", "q", generation: "g1"), b = try asked("B", "q", generation: "g1")
        let installs = ["A": "machine_a", "B": "machine_b"]
        func match(_ machine: String?, _ installs: [String: String], _ entries: [FeedEntry], generation: String? = "g1") -> FeedLinkMatch {
            FeedCards.match("s/q", generation: generation, machine: machine, installs: installs, in: entries)
        }
        XCTAssertEqual(match("machine_a", installs, [a, b]), .card(a))
        XCTAssertEqual(match("machine_b", installs, [a, b]), .card(b))
        XCTAssertEqual(match("machine_b", installs, [a, b], generation: nil), .card(b))
        XCTAssertEqual(match(nil, installs, [a, b]), .several, "an older herdr does not say")
        // The sender withdrew it or asked again: never the other machine's card.
        XCTAssertEqual(match("machine_a", installs, [b]), .gone(now: nil))
        let again = try asked("A", "q", generation: "g2")
        XCTAssertEqual(match("machine_a", installs, [again, b]), .gone(now: again))
        // No saved machine is known to be the sender: one whose install id is not known may be.
        XCTAssertEqual(match("machine_a", [:], [a]), .card(a))
        XCTAssertEqual(match("machine_a", ["B": "machine_b"], [a, b]), .card(a))
        XCTAssertEqual(match("machine_a", [:], [a, b]), .several)
        XCTAssertEqual(match("machine_c", installs, [a, b]), .gone(now: nil), "the sender is not saved here")
        // One machine saved twice lists one card twice.
        XCTAssertEqual(match("machine_a", ["A": "machine_a", "B": "machine_a"], [a, b]), .card(a))
        XCTAssertEqual(match(nil, ["A": "machine_a", "B": "machine_a"], [a, b]), .card(a))
    }

    func testAFeedNotificationSaysItsAskingAndItsMachine() {
        let full: [AnyHashable: Any] = ["feed": "s/q", "feed_generation": "g1", "feed_machine": "machine_a", "machine_id": "machine_b"]
        XCTAssertEqual(PushTapTarget(userInfo: full), .ownerFeed("s/q"))
        XCTAssertEqual(PushTapTarget.feedGeneration(full), "g1")
        XCTAssertEqual(PushTapTarget.feedMachine(full), "machine_a")
        XCTAssertEqual(PushTapTarget.feedMachine(["feed": "s/q", "machine_id": "machine_b"]), "machine_b")
        XCTAssertEqual(PushTapTarget.feedMachine(["feed": "s/q", "feed_machine": "", "machine_id": "machine_b"]), "machine_b")
        // An older herdr's: neither.
        XCTAssertEqual(PushTapTarget(userInfo: ["feed": "s/q"]), .ownerFeed("s/q"))
        XCTAssertNil(PushTapTarget.feedGeneration(["feed": "s/q"]))
        XCTAssertNil(PushTapTarget.feedMachine(["feed": "s/q"]))
        XCTAssertNil(PushTapTarget.feedMachine(["feed": "s/q", "feed_machine": 7]))
    }

    // Without a generation (an older herdr's notification, or a card that has none) the same
    // holds, on an older herdr as on one with states: the one card of that name.
    func testANotificationWithoutAnAskingOpensTheOneCardOfThatNameOnAnyHerdr() throws {
        func plain(_ machine: String?, _ source: String, _ id: String, state: FeedState? = nil) throws -> FeedEntry {
            try FeedCards.entry(FeedCardFile(source: source, id: id, card: #"{"title":"t","actions":[{"id":"ok","label":"OK"}]}"#,
                                             state: state), machine: machine)
        }
        // Older herdr on every machine.
        let card = try plain("A", "s", "q")
        XCTAssertEqual(FeedCards.match("s/q", generation: nil, in: [card]), .card(card))
        XCTAssertEqual(FeedCards.match("s/q", generation: nil, in: [card, try plain("B", "s", "q")]), .several)
        XCTAssertEqual(FeedCards.match("s/nothing", generation: nil, in: [card]), .gone(now: nil))
        XCTAssertEqual(FeedCards.match("A|s/q", generation: nil, in: [card]), .gone(now: nil),
                       "a card's id, machine and all, is not a name a notification carries")
        // Machine A's source `B|s` and machine B's source `s` both have a card `q`: the name
        // `B|s/q` is the first one's, byte for byte.
        let piped = try plain("A", "B|s", "q"), bs = try plain("B", "s", "q")
        XCTAssertEqual(piped.legacyID, bs.id)
        XCTAssertEqual(FeedCards.match("B|s/q", generation: nil, in: [piped, bs]), .card(piped))
        // A herdr with states, a card with or without a generation, an older herdr's card
        // beside another machine's with states.
        let stated = try plain("A", "s", "q", state: .unanswered)
        XCTAssertEqual(FeedCards.match("s/q", generation: nil, in: [stated]), .card(stated))
        XCTAssertEqual(FeedCards.match("s/q", generation: nil, in: [card, try plain("B", "s", "x", state: .unanswered)]), .card(card))
        let managed = try asked("A", "q", generation: "g3")
        XCTAssertEqual(FeedCards.match("s/q", generation: nil, in: [managed]), .card(managed))
        // Answered since: the answer kept for it, when there is one.
        let answer = try asked("A", "q/1111-aa", question: "q", generation: "g1", answered: "2026-12-10T13:00:00Z")
        XCTAssertEqual(FeedCards.match("s/q", generation: nil, in: [answer]), .card(answer))
        XCTAssertEqual(FeedCards.match("s/q", generation: nil, in: [answer, try asked("A", "q/2222-bb", question: "q", generation: "g2",
                                                                                    answered: "2026-12-10T14:00:00Z")]), .several)
    }

    // An answer tapped on a card goes out only when the card's machine lists that very card
    // now: the same asking and id, reading the same, waiting, listed in this run of the app.
    func testAnAnswerGoesOnlyToTheCardItsMachineListsAsItWasShown() throws {
        func plain(_ machine: String, _ json: String = #"{"title":"Pay invoice 41?","actions":[{"id":"ok","label":"Pay"}]}"#,
                   reply: String? = nil, state: FeedState? = nil, generation: String? = nil) throws -> FeedEntry {
            try FeedCards.entry(FeedCardFile(source: "s", id: "q", card: json, reply: reply, state: state,
                                             question: generation.map { FeedQuestion(id: "q", generation: $0) }), machine: machine)
        }
        // An older herdr: the card as it is listed, as ever.
        let shown = try plain("A")
        XCTAssertTrue(FeedCards.takesAnswer(shown, listed: try plain("A"), machineListed: true))
        XCTAssertFalse(FeedCards.takesAnswer(shown, listed: try plain("A"), machineListed: false),
                       "what the phone kept from an earlier run: its machine is asleep, or timed out")
        XCTAssertFalse(FeedCards.takesAnswer(shown, listed: nil, machineListed: true), "withdrawn, or only a star's copy")
        XCTAssertFalse(FeedCards.takesAnswer(shown, listed: try plain("B"), machineListed: true), "another machine's card of that name")
        XCTAssertFalse(FeedCards.takesAnswer(shown, listed: try plain("A", #"{"title":"Pay invoice 42?","actions":[{"id":"ok","label":"Pay"}]}"#),
                                             machineListed: true), "rewritten under its id")
        XCTAssertFalse(FeedCards.takesAnswer(shown, listed: try plain("A", #"{"title":"Pay invoice 41?","actions":[{"id":"ok","label":"Pay","role":"destructive"}]}"#),
                                             machineListed: true))
        XCTAssertFalse(FeedCards.takesAnswer(shown, listed: try plain("A", reply: #"{"action":"ok","at":"2026-12-10T13:00:00Z"}"#),
                                             machineListed: true), "answered from another device")
        XCTAssertFalse(FeedCards.takesAnswer(shown, listed: try plain("A", #"{"title":"Pay invoice 41?","outcome":"paid","actions":[{"id":"ok","label":"Pay"}]}"#),
                                             machineListed: true), "settled by its handler")
        // The phone's copy is from before the machine's herdr had states. The card it lists
        // now is another asking once it has a generation; without one it is the same card,
        // and the answer goes the way the listed card's herdr takes it (`FeedStore.send`).
        XCTAssertFalse(FeedCards.takesAnswer(shown, listed: try plain("A", state: .unanswered, generation: "g1"), machineListed: true))
        XCTAssertTrue(FeedCards.takesAnswer(shown, listed: try plain("A", state: .unanswered), machineListed: true))
        XCTAssertFalse(FeedCards.takesAnswer(try plain("A", state: .unanswered), listed: try plain("A"), machineListed: true),
                       "shown by a herdr with states, listed without: not answered the old way")
        // A herdr with states: the asking that was shown, while it waits.
        let asked = try plain("A", state: .unanswered, generation: "g1")
        XCTAssertTrue(FeedCards.takesAnswer(asked, listed: try plain("A", state: .unanswered, generation: "g1"), machineListed: true))
        XCTAssertFalse(FeedCards.takesAnswer(asked, listed: try plain("A", state: .unanswered, generation: "g2"), machineListed: true),
                       "asked again")
        XCTAssertFalse(FeedCards.takesAnswer(asked, listed: try plain("B", state: .unanswered, generation: "g1"), machineListed: true),
                       "two machines with the same asking")
        XCTAssertFalse(FeedCards.takesAnswer(asked, listed: try plain("A", state: .answeredWaiting, generation: "g1"), machineListed: true))
        XCTAssertFalse(FeedCards.takesAnswer(asked, listed: try self.asked("A", "q/1111-aa", question: "q", generation: "g1",
                                                                           answered: "2026-12-10T13:00:00Z"), machineListed: true),
                       "the answer kept for it is the same asking under another id")
        XCTAssertFalse(FeedCards.takesAnswer(asked, listed: try plain("A", state: .unanswered, generation: "g1"), machineListed: false))
    }

    // An answer is for the card as it read. A card without a generation that is rewritten
    // under its id is the same asking and reads otherwise.
    func testWhatACardAsksIsToldByItsBytes() throws {
        func card(_ json: String) throws -> FeedEntry {
            try FeedCards.entry(FeedCardFile(source: "s", id: "q", card: json), machine: "A")
        }
        let one = try card(#"{"title":"Pay invoice 41?","actions":[{"id":"ok","label":"Pay"}]}"#)
        let other = try card(#"{"title":"Pay invoice 42?","actions":[{"id":"ok","label":"Pay"}]}"#)
        XCTAssertEqual(one.asking, other.asking)
        XCTAssertNotEqual(one.shown, other.shown)
        XCTAssertEqual(one.shown, try card(#"{"title":"Pay invoice 41?","outcome":"paid","actions":[{"id":"ok","label":"Pay"}]}"#).shown,
                       "what happened to it since is not what it asks")
        for changed in [#""date":"2026-12-10T13:00:00Z""#, #""summary":"again""#, #""link":"https://example.com/42""#,
                        #""expires":"2026-12-11T13:00:00Z""#, #""confirm":"Sure?""#, #""input":"Why?""#] {
            XCTAssertNotEqual(one.shown, try card(#"{"title":"Pay invoice 41?",\#(changed),"actions":[{"id":"ok","label":"Pay"}]}"#).shown, changed)
        }
        XCTAssertNotEqual(one.shown, try card(#"{"title":"Pay invoice 41?","actions":[{"id":"ok","label":"Pay","role":"destructive"}]}"#).shown)
        XCTAssertNotEqual(one.shown, try card(#"{"title":"Pay invoice 41?","actions":[{"id":"ok","label":"Pay all"}]}"#).shown)
        XCTAssertNotEqual(one.shown, try card(#"{"title":"Pay invoice 41?","body":"Twice.","actions":[{"id":"ok","label":"Pay"}]}"#).shown)
        XCTAssertNotEqual(try card(#"{"title":"caf\u00e9"}"#).shown, try card(#"{"title":"cafe\u0301"}"#).shown)
    }

    func testAQuestionAndTheAnswerKeptForItAreOneAsking() throws {
        let question = try asked("A", "q", generation: "g1")
        let answer = try asked("A", "q/1111-aa", question: "q", generation: "g1", answered: "2026-12-10T13:00:00Z")
        XCTAssertEqual(question.asking, answer.asking)
        XCTAssertNotEqual(question.asking, try asked("A", "q", generation: "g2").asking, "the same id, asked again")
        XCTAssertNotEqual(question.asking, try asked("B", "q", generation: "g1").asking)
        let plain = try FeedCards.entry(FeedCardFile(source: "s", id: "q", card: #"{"title":"t"}"#), machine: "A")
        XCTAssertNotEqual(plain.asking, question.asking, "a card without a generation is its own asking")
        XCTAssertEqual(plain.asking, FeedAsking(machine: "A", source: "s", question: "q", generation: nil))
    }

    // herdr takes any bytes in an id and a generation and tells them apart by bytes.
    func testAnAskingIsItsPartsByteForByte() throws {
        // No separator to collide on: `deploy` at `blue|v2` is not `deploy|blue` at `v2`.
        XCTAssertNotEqual(try asked("A", "deploy", generation: "blue|v2").asking,
                          try asked("A", "deploy|blue", generation: "v2").asking)
        XCTAssertNotEqual(FeedAsking(machine: "A|s", source: "q", question: "x", generation: "g"),
                          FeedAsking(machine: "A", source: "s|q", question: "x", generation: "g"))
        // A composed and a decomposed é are one `String` to Swift and two generations to herdr.
        let composed = "caf\u{E9}", decomposed = "cafe\u{301}"
        XCTAssertEqual(composed, decomposed)
        XCTAssertNotEqual(try asked("A", "q", generation: composed).asking, try asked("A", "q", generation: decomposed).asking)
        let one = try asked("A", "q", generation: composed)
        XCTAssertEqual(FeedCards.match("s/q", generation: composed, in: [one]), .card(one))
        XCTAssertEqual(FeedCards.match("s/q", generation: decomposed, in: [one]), .gone(now: one))
        XCTAssertFalse(FeedCards.takesAnswer(one, listed: try asked("A", "q", generation: decomposed), machineListed: true))
        XCTAssertNotEqual(FeedAsking(machine: nil, source: "s", question: "q", generation: nil),
                          FeedAsking(machine: nil, source: "s", question: "q", generation: ""))
    }

    func testAStarGoesWithItsQuestionToTheAnswerKeptForThatAsking() throws {
        let question = try asked("A", "q", generation: "g2")
        let earlier = try asked("A", "q/1111-aa", question: "q", generation: "g1", answered: "2026-12-10T13:00:00Z")
        let answer = try asked("A", "q/2222-bb", question: "q", generation: "g2", answered: "2026-12-10T14:00:00Z")
        XCTAssertEqual(FeedCards.stars([question], servedAs: [earlier, answer]).map(\.cardID), ["q/2222-bb"])
        XCTAssertEqual(FeedCards.stars([question], servedAs: [earlier]).map(\.cardID), ["q"],
                       "an answer to another asking of it is not this question's")
        XCTAssertEqual(FeedCards.stars([question], servedAs: [try asked("B", "q/2222-bb", question: "q", generation: "g2",
                                                                          answered: "2026-12-10T14:00:00Z")]).map(\.cardID), ["q"])
        // The starred question was answered and the same id asked again: the star stays with
        // the answer to what was starred.
        let again = try asked("A", "q", generation: "g3")
        XCTAssertEqual(FeedCards.stars([question], servedAs: [again, answer]).map(\.cardID), ["q/2222-bb"])
        XCTAssertEqual(FeedCards.stars([question], servedAs: [again]).map(\.question?.generation), ["g2"],
                       "another asking under the starred id does not take the star")
        // A star from before askings were told apart keeps its copy when its id is asked anew.
        let before = try FeedCards.entry(FeedCardFile(source: "s", id: "q", card: #"{"title":"starred long ago"}"#), machine: "A")
        XCTAssertEqual(FeedCards.stars([before], servedAs: [again, answer]), [before])
        // While served, the kept copy follows the card, so it ends on the last the machine said.
        var done = answer
        done.state = .done
        XCTAssertEqual(FeedCards.stars([answer], servedAs: [done]), [done])
        XCTAssertEqual(FeedCards.stars([done], servedAs: []), [done])
        // A herdr without receipts: the star keeps the copy it was made with, as before.
        let old = try FeedCards.entry(FeedCardFile(source: "s", id: "o", card: #"{"title":"then"}"#), machine: "A")
        let now = try FeedCards.entry(FeedCardFile(source: "s", id: "o", card: #"{"title":"now"}"#), machine: "A")
        XCTAssertEqual(FeedCards.stars([old], servedAs: [now]).map(\.title), ["then"])
    }

    // A herdr with states lists two cards under another asking than the star's. The star
    // goes to the one card of its machine, source and question id that reads the same.
    func testAStarFindsItsCardWhereAHerdrWithStatesListsItUnderAnotherAsking() throws {
        let json = #"{"title":"Renew the cert?","actions":[{"id":"a","label":"A"}]}"#
        func card(_ machine: String, _ id: String, json: String = json, state: FeedState?, generation: String? = nil,
                  answered: Bool = false) throws -> FeedEntry {
            try FeedCards.entry(FeedCardFile(source: "s", id: id, card: json,
                                             reply: answered ? #"{"action":"a","at":"2026-12-10T13:00:00Z"}"# : nil, read: answered,
                                             state: state, question: generation.map { FeedQuestion(id: id, generation: $0) }),
                                machine: machine)
        }
        // An answer without receipts whose card its handler removed is kept as `<id>/<answer>`
        // with no `question`.
        let question = try card("A", "q", state: .unanswered, generation: "g1")
        let kept = try card("A", "q/1111-aa", state: .legacyAnswered, answered: true)
        XCTAssertEqual(FeedCards.stars([question], servedAs: [kept]), [kept])
        XCTAssertEqual(FeedCards.stars([try card("A", "q", state: .unanswered)], servedAs: [kept]), [kept], "a question without a generation")
        XCTAssertEqual(FeedCards.stars([question], servedAs: [kept, try card("A", "q/2222-bb", state: .legacyAnswered, answered: true)]),
                       [question], "two answers read the same: neither")
        XCTAssertEqual(FeedCards.stars([question], servedAs: [try card("A", "q/1111-aa", json: #"{"title":"Renew the other cert?"}"#,
                                                                       state: .legacyAnswered, answered: true)]), [question])
        XCTAssertEqual(FeedCards.stars([question], servedAs: [try card("B", "q/1111-aa", state: .legacyAnswered, answered: true)]), [question])
        XCTAssertEqual(FeedCards.stars([question], servedAs: [try card("A", "qq/1111-aa", state: .legacyAnswered, answered: true)]), [question])
        XCTAssertEqual(FeedCards.stars([question], servedAs: [try card("A", "q/1111-aa", state: nil, answered: true)]), [question],
                       "an older herdr: as before")
        // A question starred before its herdr had states has a generation now.
        let before = try card("A", "q", state: nil)
        XCTAssertEqual(FeedCards.stars([before], servedAs: [question]), [question])
        XCTAssertEqual(FeedCards.stars([before], servedAs: [try card("A", "q", json: #"{"title":"Renew which cert?"}"#, state: .unanswered,
                                                                     generation: "g1")]), [before], "what the id asks now reads otherwise")
        XCTAssertEqual(FeedCards.stars([question], servedAs: [try card("A", "q", state: .unanswered, generation: "g2")]), [question],
                       "the same id asked again does not take a star made on an asking")
    }

    func testAQuestionItsMachineCannotTakeAnAnswerForSaysWhyAndDoesNotWait() throws {
        // herdr serves the card's own JSON with the reason, e.g. a question in a source with
        // receipts that names no generation.
        let why = "This card can't be answered: its source is in receipt mode and the card has no receipt_generation."
        let card = try FeedCards.entry(
            FeedCardFile(source: "s", id: "q", card: #"{"title":"t","actions":[{"id":"a","label":"A"}]}"#,
                         error: why, read: false, state: .informational))
        XCTAssertEqual(card.problem, why)
        XCTAssertFalse(card.isPending())
        XCTAssertNil(try asked("A", "q").problem)
    }

    func testWhatTheSourcesProgramPrintedIsTheAnswersOutputOnceItTookIt() {
        XCTAssertEqual(FeedWake(status: "woken", detail: "queued as job 41").output, "queued as job 41")
        XCTAssertNil(FeedWake(status: "woken", detail: "queued as job 41").note)
        XCTAssertNil(FeedWake(status: "pending", detail: "on-reply exited 1").output)
        XCTAssertEqual(FeedWake(status: "failed", detail: "on-reply exited 1").note, "on-reply exited 1")
    }

    func testCallsFromBeforeGenerationsCompileAndSendWhatTheyDid() async throws {
        let recorder = Recorder()
        let client = HerdrClient(transport: recorder)
        // By name alone, as a caller from before may hold it: one function, not a choice of two.
        let act = client.feedAct
        _ = try await act("kg", "mod", "ok", nil)
        XCTAssertEqual(recorder.params[0] as NSDictionary, ["source": "kg", "id": "mod", "action": "ok"])
        let file: (String, String, String?, String?, String?, Bool?) -> FeedCardFile = FeedCardFile.init(source:id:card:reply:error:read:)
        XCTAssertNil(file("s", "x", "{}", nil, nil, nil).state)
    }

    func testReadMarksGoUpAThousandARequest() async throws {
        let recorder = Recorder()
        try await HerdrClient(transport: recorder).feedMark((0..<2001).map { (source: "kg", id: "\($0)") }, read: true)
        XCTAssertEqual(recorder.params.map { ($0["cards"] as? [Any])?.count }, [1000, 1000, 1])
    }

    func testNewestFirstKeepsUndatedCardsLast() throws {
        let cards = try [#"{"title":"u"}"#, #"{"title":"old","date":"2026-11-03T07:00:00Z"}"#,
                         #"{"title":"new","date":"2026-11-04T07:00:00Z"}"#]
            .enumerated().map { try FeedCards.entry(FeedCardFile(source: "s", id: "\($0.offset)", card: $0.element)) }
        XCTAssertEqual(FeedCards.newestFirst(cards).map(\.title), ["new", "old", "u"])
    }
}
