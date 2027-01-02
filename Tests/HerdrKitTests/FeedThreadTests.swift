import XCTest
@testable import HerdrKit

/// The Unified Feed (#106): cards as workstream threads in the owner's four buckets, their
/// timeline, in the publisher's priority order.
final class FeedThreadTests: XCTestCase {
    private func file(_ id: String, _ card: String, source: String = "fleet", state: FeedState? = .informational,
                      reply: String? = nil, question: FeedQuestion? = nil, receipt: FeedReceipt? = nil,
                      error: String? = nil, steps: [FeedStep]? = nil) -> FeedCardFile {
        FeedCardFile(source: source, id: id, card: card, reply: reply, error: error, read: false, state: state,
                     question: question, receipt: receipt, steps: steps)
    }

    private func entries(_ files: [FeedCardFile], machine: String = "m1") throws -> [FeedEntry] {
        try files.map { try FeedCards.entry($0, machine: machine) }
    }

    private let now = FeedCards.parseDate("2026-12-18T12:00:00Z")!

    func testTheWorkBlockIsReadFieldByField() throws {
        let card = #"{"title":"t","work":{"state":"blocked","priority":15.5,"blocked_on":"you: pick a vendor","blocked_since":"2026-12-15T22:10:00Z","progress":7,"eta":"12-17 4:25 PM PST","agent":"host:main/w18"}}"#
        let entry = try FeedCards.entry(file("q-a", card))
        XCTAssertEqual(entry.work?.state, .blocked)
        XCTAssertEqual(entry.work?.priority, 15.5)
        XCTAssertNil(entry.work?.progress, "a field of the wrong type is dropped alone")
        XCTAssertEqual(entry.work?.agent, "host:main/w18")
        XCTAssertTrue(entry.work?.waitsForOwner == true)
        // An unknown state, or a block that is not an object, is no work; the card still reads.
        XCTAssertNil(try FeedCards.entry(file("q-b", #"{"title":"t","work":{"state":"paused"}}"#)).work)
        XCTAssertNil(try FeedCards.entry(file("q-c", #"{"title":"t","work":[1]}"#)).work)
        // A card saved before work (the cache, stars) still decodes.
        let old = try JSONDecoder().decode(FeedEntry.self, from: Data(#"{"id":"x","source":"s","cardID":"c","title":"t","body":"","actions":[]}"#.utf8))
        XCTAssertNil(old.work)
        XCTAssertNil(old.history)
        // And one saved with it keeps it.
        XCTAssertEqual(try JSONDecoder().decode(FeedEntry.self, from: JSONEncoder().encode(entry)).work, entry.work)
    }

    func testAMalformedHistoryOrMessageNeverFailsTheListing() throws {
        let json = #"""
        {"cards":[{"source":"fleet","id":"q-a","card":"{\"title\":\"t\"}","read":false,"state":"informational",
          "history":[{"at":"2026-12-17T21:03:11Z","kind":"merged","text":"PR #36 merged","by":"w12"},{"kind":7},"x"]}],
         "messages":[{"source":"fleet","id":"q-a","message":"m1","at":"2026-12-17T21:05:00Z","text":"why?"},{"text":1}]}
        """#
        let listing = try JSONDecoder().decode(HerdrClient.FeedListing.self, from: Data(json.utf8))
        XCTAssertEqual(listing.cards?.first?.steps?.map(\.kind), ["merged"])
        XCTAssertEqual(listing.messages?.map(\.message), ["m1"])
        // An older herdr sends neither: no history, and no discussion offered.
        let old = try JSONDecoder().decode(HerdrClient.FeedListing.self, from: Data(#"{"cards":[]}"#.utf8))
        XCTAssertNil(old.messages)
    }

    /// What is kept from one reading to the next never shows an older card: with it the threads
    /// are those built from nothing, and only the thread that changed has a new version.
    func testThreadsKeptBetweenReadingsAreThoseBuiltAnew() async throws {
        func reading(_ step: String) throws -> [FeedEntry] {
            try entries([
                file("a", #"{"title":"a"}"#, steps: [FeedStep(at: "2026-12-17T21:00:00Z", kind: "note", text: step, by: "w1")]),
                file("b", #"{"title":"b"}"#),
            ])
        }
        let memory = FeedThreadMemory()
        let first = try reading("zebra"), second = try reading("giraffe")
        let before = FeedThreads.threads(first, at: now, memory: memory)
        let (a, b) = (FeedThreads.key(first[0]), FeedThreads.key(first[1]))
        let (versionA, versionB) = (memory.version(a), memory.version(b))
        let after = FeedThreads.threads(second, at: now, memory: memory)
        XCTAssertEqual(after, FeedThreads.threads(second, at: now))
        XCTAssertNotEqual(after, before)
        XCTAssertNotEqual(memory.version(a), versionA)
        XCTAssertEqual(memory.version(b), versionB)

        let searcher = FeedSearcher()
        func cards(_ threads: [FeedThread], _ version: Int) -> [FeedSearcher.Card] {
            threads.map { .init(thread: $0, messages: [], version: $0.key == a ? version : 0) }
        }
        let old = await searcher.search("ZEBRA", in: cards(before, 1))
        XCTAssertEqual(old, [a])
        let gone = await searcher.search("zebra", in: cards(after, 2)), new = await searcher.search("girafe", in: cards(after, 2))
        XCTAssertEqual(gone, [])
        XCTAssertEqual(new, [])
        let found = await searcher.search("giraffe", in: cards(after, 2))
        XCTAssertEqual(found, [a])
    }

    func testEachRuleOfTheFourBucketsAndItsPrecedence() throws {
        let q = #","actions":[{"id":"ok","label":"OK"}]"#
        let list = try entries([
            // An open question beats moving work.
            file("open", #"{"title":"open"\#(q),"work":{"state":"moving","priority":3}}"#, state: .unanswered),
            // Blocked on the owner without a question.
            file("you", #"{"title":"you","work":{"state":"blocked","blocked_on":"你: 决定","priority":1}}"#),
            file("vendor", #"{"title":"vendor","work":{"state":"blocked","blocked_on":"vendor","blocked_since":"2026-12-15T00:00:00Z"}}"#),
            file("overdue", #"{"title":"overdue"}"#, state: .overdue),
            file("broken", #"{"title":"broken"\#(q)}"#, state: .unanswered, error: "missing generation"),
            file("moving", #"{"title":"moving","work":{"state":"moving"}}"#),
            file("waiting", #"{"title":"waiting"}"#, state: .answeredWaiting),
            file("done", #"{"title":"done","work":{"state":"done"}}"#),
            file("info", #"{"title":"info"}"#),
        ])
        let buckets = Dictionary(uniqueKeysWithValues: list.map { ($0.cardID, FeedThreads.bucket($0, at: now)) })
        XCTAssertEqual(buckets, ["open": .needsYou, "you": .needsYou, "vendor": .blocked, "overdue": .blocked,
                                 "broken": .blocked, "moving": .moving, "waiting": .moving, "done": .settled,
                                 "info": .settled])
    }

    func testOrderInsideEachBucketAcrossMachines() throws {
        let a = try entries([
            file("b1", #"{"title":"b1","work":{"state":"blocked","blocked_on":"x","blocked_since":"2026-12-17T00:00:00Z"}}"#),
            file("wait", #"{"title":"wait","work":{"state":"blocked","blocked_on":"x","until":"2026-12-19T00:00:00Z"}}"#),
            file("m-old", #"{"title":"m-old","work":{"state":"moving","progress_at":"2026-12-18T01:00:00Z"}}"#),
            file("s-old", #"{"title":"s-old","date":"2026-12-10T00:00:00Z"}"#),
        ], machine: "m1")
        let b = try entries([
            file("b2", #"{"title":"b2","work":{"state":"blocked","blocked_on":"x","blocked_since":"2026-12-15T00:00:00Z"}}"#),
            file("m-new", #"{"title":"m-new","work":{"state":"moving","progress_at":"2026-12-18T09:00:00Z"}}"#),
            file("m-first", #"{"title":"m-first","work":{"state":"moving","priority":1,"progress_at":"2026-12-01T00:00:00Z"}}"#),
            file("s-new", #"{"title":"s-new","date":"2026-12-17T00:00:00Z"}"#),
        ], machine: "m2")
        let order = FeedThreads.threads(a + b, at: now).map(\.head.cardID)
        // Every bucket newest event first, whatever the priority; a wait with no event last.
        XCTAssertEqual(order, ["b1", "b2", "wait", "m-new", "m-old", "m-first", "s-new", "s-old"])
    }

    func testTheNewestEventPutsACardOnTopOfItsBucket() throws {
        let q = #","actions":[{"id":"ok","label":"OK"}]"#
        let base = try entries([
            file("p2", #"{"title":"p2","work":{"state":"moving","priority":2,"progress_at":"2026-12-18T08:00:00Z"}}"#),
            file("p41", #"{"title":"p41","work":{"state":"moving","priority":41,"progress_at":"2026-12-18T07:00:00Z"}}"#),
            file("none", #"{"title":"none","work":{"state":"moving","progress_at":"2026-12-18T06:00:00Z"}}"#),
            file("ask2", #"{"title":"ask2","date":"2026-12-18T09:00:00Z"\#(q),"work":{"state":"moving","priority":2}}"#, state: .unanswered),
            file("ask9", #"{"title":"ask9","date":"2026-12-18T08:30:00Z"\#(q),"work":{"state":"moving","priority":9}}"#, state: .unanswered),
            file("s-a", #"{"title":"s-a","work":{"state":"done","ended_at":"2026-12-18T01:00:00Z"}}"#),
            file("s-b", #"{"title":"s-b","work":{"state":"done","ended_at":"2026-12-18T02:00:00Z"}}"#),
        ])
        func order(_ list: [FeedEntry], _ messages: [String: [FeedMessage]] = [:]) -> [String] {
            FeedThreads.threads(list, messages: messages, at: now).map(\.head.cardID)
        }
        XCTAssertEqual(order(base), ["ask2", "ask9", "p2", "p41", "none", "s-b", "s-a"])
        // The owner just answered p41 (priority 41): it goes on top of 进行中, above #2.
        var answered = base
        let i = answered.firstIndex { $0.cardID == "p41" }!
        answered[i].reply = FeedReply(action: nil, text: "go", at: FeedCards.parseDate("2026-12-18T11:00:00Z"))
        XCTAssertEqual(order(answered), ["ask2", "ask9", "p41", "p2", "none", "s-b", "s-a"])
        // A message about the card without priority, or about a settled one, does the same.
        let message = FeedMessage(source: "fleet", id: "none", message: "m", at: "2026-12-18T11:30:00Z", text: "how is it?")
        let settled = FeedMessage(source: "fleet", id: "s-a", message: "n", at: "2026-12-18T11:30:00Z", text: "again?")
        let messages = [FeedThreads.key(machine: "m1", source: "fleet", id: "none"): [message],
                        FeedThreads.key(machine: "m1", source: "fleet", id: "s-a"): [settled]]
        XCTAssertEqual(order(base, messages), ["ask2", "ask9", "none", "p2", "p41", "s-a", "s-b"])
        // So does a new step, in 需要你 as anywhere.
        var stepped = base
        let j = stepped.firstIndex { $0.cardID == "ask9" }!
        stepped[j].history = [FeedStep(at: "2026-12-18T10:00:00Z", kind: "reply", text: "done", by: "w1")]
        XCTAssertEqual(order(stepped), ["ask9", "ask2", "p2", "p41", "none", "s-b", "s-a"])
        // Blocked: the newest block first.
        let blocked = try entries([
            file("old", #"{"title":"old","work":{"state":"blocked","blocked_on":"x","priority":1,"blocked_since":"2026-12-10T00:00:00Z"}}"#),
            file("new", #"{"title":"new","work":{"state":"blocked","blocked_on":"x","priority":5,"blocked_since":"2026-12-17T00:00:00Z"}}"#),
        ])
        XCTAssertEqual(order(blocked), ["new", "old"])
    }

    func testEveryCardThatAsksTakesTheOwnersWords() throws {
        let choice = try FeedCards.entry(file("c", #"{"title":"c","actions":[{"id":"a","label":"A"},{"id":"b","label":"B"}]}"#, state: .unanswered))
        XCTAssertNil(choice.input)
        XCTAssertEqual(choice.replyPlaceholder, "输入回复或补充说明…")
        XCTAssertFalse(choice.isAckOnly)
        // A 知道了 card keeps its button and has the field too.
        let ack = try FeedCards.entry(file("k", #"{"title":"k","actions":[{"id":"ack","label":"知道了"}]}"#, state: .unanswered))
        XCTAssertEqual(ack.actions.map(\.label), ["知道了"])
        XCTAssertNotNil(ack.replyPlaceholder)
        XCTAssertTrue(ack.isAckOnly)
        // The card's own placeholder, unless it is blank.
        XCTAssertEqual(try FeedCards.entry(file("i", #"{"title":"i","input":"Why?"}"#)).replyPlaceholder, "Why?")
        XCTAssertEqual(try FeedCards.entry(file("e", #"{"title":"e","input":" "}"#)).replyPlaceholder, "输入回复或补充说明…")
        // A card that asks nothing takes no answer.
        XCTAssertNil(try FeedCards.entry(file("n", #"{"title":"n","work":{"state":"moving"}}"#)).replyPlaceholder)
    }

    func testRealQuestionsComeBeforeCardsThatOnlyWantAnAck() throws {
        let q = #","actions":[{"id":"ok","label":"OK"},{"id":"no","label":"No"}]"#
        let list = try entries([
            // The fleet's ack rounds carry an `input` too; another source may name the button only.
            file("ack-new", #"{"title":"a","date":"2026-12-18T11:00:00Z","input":"Your answer","actions":[{"id":"ack","label":"知道了"}]}"#, state: .unanswered),
            file("ack-old", #"{"title":"a","date":"2026-12-18T10:00:00Z","actions":[{"id":"seen","label":"知道了"}]}"#, state: .unanswered),
            file("ask-old", #"{"title":"q","date":"2026-12-10T00:00:00Z"\#(q)}"#, state: .unanswered),
            file("ask-new", #"{"title":"q","date":"2026-12-17T00:00:00Z"\#(q)}"#, state: .unanswered),
            file("words", #"{"title":"q","date":"2026-12-09T00:00:00Z","input":"Why?"}"#, state: .unanswered),
            // One button that is a decision, and work blocked on the owner, are no mere acks.
            file("one", #"{"title":"q","date":"2026-12-08T00:00:00Z","actions":[{"id":"ship","label":"Ship"}]}"#, state: .unanswered),
            file("you", #"{"title":"q","date":"2026-12-07T00:00:00Z","actions":[{"id":"ack","label":"知道了"}],"work":{"state":"blocked","blocked_on":"you: pick"}}"#, state: .unanswered),
            file("moving", #"{"title":"m","work":{"state":"moving","progress_at":"2026-12-18T11:30:00Z"}}"#),
        ])
        XCTAssertEqual(FeedThreads.threads(list, at: now).map(\.head.cardID),
                       ["ask-new", "ask-old", "words", "one", "you", "ack-new", "ack-old", "moving"])
    }

    func testARequestShowsAsACardUntilASourceTakesItOn() throws {
        let sha = String(repeating: "c", count: 64)
        let request = FeedRequest(request: "r1", source: "fleet", title: "Redis 稳定性研究", body: "look into reconnects",
                                  at: "2026-12-18T11:59:00Z",
                                  images: [FeedImage(sha256: sha, mime: "image/png", size: 3, name: "a.png")])
        let old = FeedRequest(request: "r0", source: "fleet", title: "old", body: "", at: "2026-12-01T00:00:00Z")
        let moving = try entries([file("m", #"{"title":"m","work":{"state":"moving","progress_at":"2026-12-18T11:00:00Z"}}"#)])
        let waiting = FeedThreads.waitingRequests([request, old], cards: moving, machine: "m1", at: now)
        XCTAssertEqual(waiting.map(\.cardID), ["r1"], "a request past the window is not shown")
        let card = waiting[0]
        XCTAssertEqual(card.request, request)
        XCTAssertEqual(card.title, "Redis 稳定性研究")
        XCTAssertEqual(card.images?.count, 1)
        XCTAssertFalse(card.isPending(at: now), "nothing to answer on a request")
        let threads = FeedThreads.threads(moving + waiting, at: now)
        XCTAssertEqual(threads.map(\.head.cardID), ["r1", "m"], "a request just sent is on top of 进行中")
        XCTAssertEqual(threads[0].bucket, .moving)
        // The source publishes a card for it: the request is no longer a card of its own.
        let taken = try entries([file("redis", #"{"title":"Redis","from":"owner/r1","work":{"state":"moving"}}"#)])
        XCTAssertEqual(taken[0].from, "owner/r1")
        XCTAssertTrue(FeedThreads.waitingRequests([request], cards: taken, machine: "m1", at: now).isEmpty)
        // A follow-up sent on the request stays on it while it waits, then goes with the card
        // that took it on, before that card's own, even one of another source.
        let early = FeedMessage(source: "fleet", id: "r1", message: "m1", at: "2026-12-18T11:50:00Z", text: "and the replicas")
        let own = FeedMessage(source: "fleet", id: "redis", message: "m2", at: "2026-12-18T11:55:00Z", text: "later")
        let key = { (id: String) in FeedThreads.key(machine: "m1", source: "fleet", id: id) }
        let sent = [key("r1"): [early], key("redis"): [own]]
        XCTAssertEqual(FeedThreads.followingRequests(sent, cards: waiting), sent)
        XCTAssertEqual(FeedThreads.threads(waiting, messages: sent, at: now)[0].updatedAt, max(early.date!, card.date!))
        XCTAssertEqual(FeedThreads.followingRequests(sent, cards: taken + taken), [key("redis"): [early, own]])
        // The same token on another machine is another request.
        let elsewhere = [FeedThreads.key(machine: "m2", source: "fleet", id: "r1"): [early]]
        XCTAssertEqual(FeedThreads.followingRequests(elsewhere, cards: taken), elsewhere)
        // A `from` of the wrong type is dropped alone.
        XCTAssertNil(try FeedCards.entry(file("x", #"{"title":"x","from":7}"#)).from)
        // The request card survives the cache.
        XCTAssertEqual(try JSONDecoder().decode(FeedEntry.self, from: JSONEncoder().encode(card)).request, request)
    }

    func testKeptRoundsFoldIntoTheirCardAndTheTimelineInterleaves() throws {
        let g1 = FeedQuestion(id: "q-a", generation: "g1")
        let g2 = FeedQuestion(id: "q-a", generation: "g2")
        let steps = [FeedStep(at: "2026-12-17T10:30:00Z", kind: "merged", text: "PR merged", by: "w12"),
                     FeedStep(at: "2026-12-17T11:10:00Z", kind: "note", text: "because X", by: "orch", re: "m1")]
        let list = try entries([
            file("q-a/ans1", #"{"title":"Round one?","date":"2026-12-17T09:00:00Z","actions":[{"id":"go","label":"Go"}]}"#,
                 state: .done, reply: #"{"action":"go","at":"2026-12-17T10:00:00Z"}"#, question: g1,
                 receipt: FeedReceipt(text: "shipped", by: "orch", at: "2026-12-17T10:20:00Z")),
            file("q-a", #"{"title":"Round two?","date":"2026-12-17T12:00:00Z","actions":[{"id":"go","label":"Go"}]}"#,
                 state: .unanswered, question: g2, steps: steps),
        ])
        let threads = FeedThreads.threads(list, at: now)
        XCTAssertEqual(threads.count, 1, "the kept answer folds into its card")
        let thread = threads[0]
        XCTAssertEqual(thread.head.cardID, "q-a")
        XCTAssertEqual(thread.bucket, .needsYou)
        XCTAssertEqual(thread.round, 2)
        XCTAssertEqual(thread.previous?.cardID, "q-a/ans1")
        let message = FeedMessage(source: "fleet", id: "q-a", message: "m1", at: "2026-12-17T11:00:00Z", text: "why?")
        let timeline = thread.timeline(messages: [message])
        XCTAssertEqual(timeline.map(\.kind), [.asked, .answered, .receipt(done: true), .step("merged"), .message, .reply, .asked])
        XCTAssertEqual(timeline.map(\.round), [1, 1, 1, nil, nil, nil, 2])
        XCTAssertTrue(timeline[4].answered, "a step whose re names the message is its reply")
        // A discussion turn answers nothing: the card still waits for the owner.
        XCTAssertTrue(thread.head.isPending(at: now))
    }

    func testAnAnswerWithItsAskerKeepsTheWorkstreamMovingOrBlocked() throws {
        let card = #"{"title":"t","date":"2026-12-17T09:00:00Z","work":{"state":"done"}}"#
        let waiting = try entries([file("q-a", card), file("q-a/x", card, state: .answeredWaiting,
                                                           reply: #"{"text":"ok","at":"2026-12-17T10:00:00Z"}"#)])
        XCTAssertEqual(FeedThreads.threads(waiting, at: now).first?.bucket, .moving)
        let overdue = try entries([file("q-a", card), file("q-a/x", card, state: .overdue,
                                                           reply: #"{"text":"ok","at":"2026-12-17T10:00:00Z"}"#)])
        XCTAssertEqual(FeedThreads.threads(overdue, at: now).first?.bucket, .blocked)
    }

    func testNamesAreTheirBytesAndPrioritiesStayShowable() throws {
        // "café" composed and decomposed: two cards to herdr, so two threads here.
        let list = try entries([file("caf\u{E9}", #"{"title":"one"}"#), file("cafe\u{301}", #"{"title":"two"}"#)])
        let two = FeedThreads.threads(list, at: now)
        XCTAssertEqual(Set(two.map(\.id)).count, 2)   // two rows to SwiftUI and to a drag
        // Two replies whose `re` differ only by normalization stay two steps.
        let steps = [FeedStep(at: "2026-12-18T10:00:00Z", kind: "reply", re: "caf\u{E9}"),
                     FeedStep(at: "2026-12-18T10:00:00Z", kind: "reply", re: "cafe\u{301}")]
        let replied = try entries([file("q", #"{"title":"q"}"#, steps: steps)])
        XCTAssertEqual(FeedThreads.threads(replied, at: now).first?.steps.count, 2)
        XCTAssertNotEqual(FeedThreads.exact("caf\u{E9}"), FeedThreads.exact("cafe\u{301}"))
        // A priority no badge can show (1e20 traps an Int) is no priority.
        let huge = try entries([file("a", #"{"title":"a","work":{"state":"moving","priority":1e20}}"#)])
        XCTAssertNil(huge[0].work?.priority)
        XCTAssertEqual(huge[0].work?.state, .moving)
    }

    func testRoundsWithOneDateGoByTheirAnswersAndTheLiveCardLast() throws {
        let card = #"{"title":"t","date":"2026-12-17T09:00:00Z"}"#
        // Listed newest first, all under one card date.
        let list = try entries([
            file("q-a/2", card, state: .done, reply: #"{"text":"two","at":"2026-12-17T11:00:00Z"}"#,
                 question: FeedQuestion(id: "q-a", generation: "g2")),
            file("q-a/1", card, state: .done, reply: #"{"text":"one","at":"2026-12-17T10:00:00Z"}"#,
                 question: FeedQuestion(id: "q-a", generation: "g1")),
        ])
        let thread = try XCTUnwrap(FeedThreads.threads(list, at: now).first)
        XCTAssertEqual(thread.head.cardID, "q-a/2")
        XCTAssertEqual(thread.previous?.cardID, "q-a/1")
    }

    func testAnOlderRoundStillWithItsAskerKeepsTheCardOpen() throws {
        let card = #"{"title":"t","date":"2026-12-17T09:00:00Z"}"#
        let list = try entries([
            file("q-a/1", card, state: .overdue, reply: #"{"text":"one","at":"2026-12-17T10:00:00Z"}"#,
                 question: FeedQuestion(id: "q-a", generation: "g1")),
            file("q-a/2", card, state: .done, reply: #"{"text":"two","at":"2026-12-17T11:00:00Z"}"#,
                 question: FeedQuestion(id: "q-a", generation: "g2")),
        ])
        XCTAssertEqual(FeedThreads.threads(list, at: now).first?.bucket, .blocked)
    }

    func testWhatTheWorkWaitsOnIsPartOfTheCard() throws {
        let a = try FeedCards.entry(file("q", #"{"title":"t","work":{"state":"blocked","blocked_on":"you: approve A","progress":"1"}}"#))
        let b = try FeedCards.entry(file("q", #"{"title":"t","work":{"state":"blocked","blocked_on":"you: approve B","progress":"1"}}"#))
        let c = try FeedCards.entry(file("q", #"{"title":"t","work":{"state":"blocked","blocked_on":"you: approve A","progress":"2"}}"#))
        XCTAssertNotEqual(a.shown, b.shown)
        XCTAssertEqual(a.shown, c.shown)   // progress moves on while the owner reads
        let next = try FeedCards.entry(file("q", #"{"title":"t","work":{"state":"blocked","blocked_on":"you: approve A","progress":"1","next":"send $400 to B"}}"#))
        XCTAssertNotEqual(a.shown, next.shown)   // every other work field is part of the card
    }

    func testOnlyTheLiveCardsWorkIsCurrentAndEveryRoundsStateCounts() throws {
        // A kept answer whose card once waited on the owner: done now, so not needs-you.
        let kept = try entries([file("q-a/1", #"{"title":"t","date":"2026-12-17T09:00:00Z","work":{"state":"blocked","blocked_on":"you: approve"}}"#,
                                     state: .done, reply: #"{"text":"ok","at":"2026-12-17T10:00:00Z"}"#,
                                     question: FeedQuestion(id: "q-a", generation: "g1"))])
        XCTAssertEqual(FeedThreads.threads(kept, at: now).first?.bucket, .settled)
        XCTAssertNil(FeedThreads.threads(kept, at: now).first?.work)
        // herdr's own copy of an answered card its script removed, as an older herdr serves
        // it: `<id>@<time>`, with no state and no question.
        let older = try entries([file("q-a@1793872800", #"{"title":"t","date":"2026-12-17T09:00:00Z","work":{"state":"blocked","blocked_on":"you: approve","until":"2026-12-19T00:00:00Z","priority":1}}"#,
                                      state: nil, reply: #"{"text":"ok","at":"2026-12-17T10:00:00Z"}"#)])
        XCTAssertTrue(older[0].isKept)
        let thread = try XCTUnwrap(FeedThreads.threads(older, at: now).first)
        XCTAssertEqual(thread.bucket, .settled)   // answered, not the old "you: approve"
        XCTAssertNil(thread.work)                 // no old wait or priority shown as current
        XCTAssertNil(thread.priority)
        // A kept round a herdr with receipts names by its question, failed: blocked, no old work.
        let failed = try entries([file("q-b/x", #"{"title":"t","work":{"state":"blocked","blocked_on":"you: approve","until":"2026-12-19T00:00:00Z"}}"#,
                                       state: .failed, reply: #"{"text":"ok","at":"2026-12-17T10:00:00Z"}"#,
                                       question: FeedQuestion(id: "q-b", generation: "g1"))])
        XCTAssertEqual(FeedThreads.threads(failed, at: now).first?.bucket, .blocked)
        XCTAssertNil(FeedThreads.threads(failed, at: now).first?.work)
        // With the live card back, its work is the thread's.
        let live = try entries([file("q-b", #"{"title":"t","work":{"state":"moving","priority":2}}"#,
                                     question: FeedQuestion(id: "q-b", generation: "g2"))])
        XCTAssertEqual(FeedThreads.threads(failed + live, at: now).first?.work?.priority, 2)
        // A live card without a question whose id has an "@" but no reply is not a copy.
        XCTAssertFalse(try FeedCards.entry(file("deploy@1793872800", #"{"title":"t"}"#, state: nil)).isKept)
        XCTAssertFalse(try FeedCards.entry(file("me@host", #"{"title":"t"}"#, state: nil,
                                                reply: #"{"text":"ok","at":"2026-12-17T10:00:00Z"}"#)).isKept)
        // An overdue round whose reply can't be read still blocks the thread.
        let unread = try entries([
            file("q-a/1", #"{"title":"t","date":"2026-12-17T09:00:00Z"}"#, state: .overdue, reply: "not json",
                 question: FeedQuestion(id: "q-a", generation: "g1")),
            file("q-a/2", #"{"title":"t","date":"2026-12-17T09:00:00Z"}"#, state: .done, reply: #"{"text":"two","at":"2026-12-17T11:00:00Z"}"#,
                 question: FeedQuestion(id: "q-a", generation: "g2")),
        ])
        XCTAssertEqual(FeedThreads.threads(unread, at: now).first?.bucket, .blocked)
    }

    func testASpanOfTime() {
        XCTAssertEqual(FeedTime.span(3 * 3600 + 12 * 60), "3 h 12 min")
        XCTAssertEqual(FeedTime.span(53 * 3600 + 40 * 60), "2 d 5 h")
    }
    // MARK: - (B) the owner's order, new cards, answers held to the card shown

    func testTheOwnersNewerOrderTakesPlacesOneToN() throws {
        func work(_ p: Double, orderAt: String? = nil) -> String {
            #"{"title":"t","work":{"state":"moving","priority":\#(p)\#(orderAt.map { #","order_at":"\#($0)""# } ?? "")}}"#
        }
        let cards = try entries([file("a", work(1)), file("b", work(2)), file("c", work(3)),
                                 file("z", work(1), source: "other")])
        let key = FeedThreads.orderKey(machine: "m1", source: "fleet")
        let order = FeedOrder(source: "fleet", order: ["c", "a"], orderAt: "2026-12-18T10:00:00Z")
        let ordered = FeedThreads.threads(cards, orders: [key: order], at: now)
        XCTAssertEqual(ordered.filter { $0.head.source == "fleet" }.map(\.head.cardID), ["c", "a", "b"])
        XCTAssertEqual(ordered.first { $0.head.cardID == "c" }?.priority, 1)
        XCTAssertEqual(ordered.first { $0.head.cardID == "z" }?.priority, 1, "another source keeps its own")
        // Once the publisher says it applied that order, its priorities are the order.
        let applied = try entries([file("a", work(1, orderAt: "2026-12-18T10:00:00Z")), file("b", work(2)), file("c", work(3))])
        XCTAssertEqual(FeedThreads.threads(applied, orders: [key: order], at: now).map(\.head.cardID), ["a", "b", "c"])
        // A move not written yet counts at once.
        let pending = FeedOrder(source: "fleet", order: ["b"], orderAt: "")
        XCTAssertEqual(FeedThreads.threads(applied, orders: [key: pending], at: now).map(\.head.cardID), ["b", "a", "c"])
        XCTAssertEqual(FeedThreads.moved(["a", "b", "c"], from: [2], to: 0), ["c", "a", "b"])
        XCTAssertEqual(FeedThreads.moved(["a", "b", "c"], from: [0], to: 3), ["b", "c", "a"])
    }

    func testTheListingCarriesOrdersRequestsAndRevisions() throws {
        let json = #"""
        {"type":"feed_list","cards":[{"source":"fleet","id":"q-a","card":"{\"title\":\"t\"}","revision":"ab12"}],
         "orders":[{"source":"fleet","order":["q-a"],"order_at":"2026-12-18T10:00:00Z"},{"source":1}],
         "requests":[{"request":"r1","source":"fleet","title":"Do it","at":"2026-12-18T09:00:00Z"}]}
        """#
        let listing = try JSONDecoder().decode(HerdrClient.FeedListing.self, from: Data(json.utf8))
        XCTAssertEqual(listing.orders, [FeedOrder(source: "fleet", order: ["q-a"], orderAt: "2026-12-18T10:00:00Z")])
        XCTAssertEqual(listing.requests?.first?.body, "")
        XCTAssertEqual(try FeedCards.entry(XCTUnwrap(listing.cards?.first)).revision, "ab12")
        let old = try JSONDecoder().decode(HerdrClient.FeedListing.self, from: Data(#"{"cards":[]}"#.utf8))
        XCTAssertNil(old.orders, "no reordering offered")
        XCTAssertNil(old.requests, "no new card offered")
    }

    /// Answers each method with a canned line and records what was sent.
    private final class Scripted: HerdrTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var sent: [(String, [String: Any])] = []
        let replies: [String: String]
        init(_ replies: [String: String]) { self.replies = replies }
        var calls: [(String, [String: Any])] { lock.withLock { sent } }

        func roundTrip(_ requestLine: String) async throws -> String {
            let request = try JSONSerialization.jsonObject(with: Data(requestLine.utf8)) as? [String: Any]
            let method = request?["method"] as? String ?? ""
            lock.withLock { sent.append((method, request?["params"] as? [String: Any] ?? [:])) }
            return replies[method] ?? #"{"id":"1","result":{"type":"feed_act","output":null}}"#
        }

        func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { $0.finish() }
        }
    }

    private static func failure(_ code: String) -> String {
        #"{"id":"1","error":{"code":"\#(code)","message":"no"}}"#
    }

    func testAnAnswerIsHeldToTheCardShownWhereItsHerdrCan() async throws {
        let held = Scripted([:])
        _ = try await HerdrClient(transport: held).feedAnswer(source: "s", id: "q", generation: "g", revision: "r",
                                                              action: "ok", text: nil)
        XCTAssertEqual(held.calls.map(\.0), ["feed.act_shown"])
        XCTAssertEqual(held.calls[0].1 as NSDictionary, ["source": "s", "id": "q", "generation": "g", "revision": "r", "action": "ok"])
        // A card herdr can't hold, or an older herdr: feed.act, as before.
        for reply in [Self.failure("feed_card_unguarded"), Self.failure("unknown_method")] {
            let open = Scripted(["feed.act_shown": reply])
            _ = try await HerdrClient(transport: open).feedAnswer(source: "s", id: "q", generation: "g", revision: "r",
                                                                  action: "ok", text: nil)
            XCTAssertEqual(open.calls.map(\.0), ["feed.act_shown", "feed.act"])
        }
        // A card changed since it was shown is refused, never answered anyway.
        let changed = Scripted(["feed.act_shown": Self.failure("feed_card_changed")])
        do {
            _ = try await HerdrClient(transport: changed).feedAnswer(source: "s", id: "q", generation: "g", revision: "r",
                                                                     action: "ok", text: nil)
            XCTFail("answered a changed card")
        } catch let error as APIError { XCTAssertEqual(error.code, "feed_card_changed") }
        XCTAssertEqual(changed.calls.map(\.0), ["feed.act_shown"])
        // Without a revision: feed.act alone.
        let none = Scripted([:])
        _ = try await HerdrClient(transport: none).feedAnswer(source: "s", id: "q", generation: "g", action: "ok", text: nil)
        XCTAssertEqual(none.calls.map(\.0), ["feed.act"])
    }

    func testAnOrderGoesOverTheOneShown() async throws {
        let ok = #"{"id":"1","result":{"type":"feed_ordered","source":"fleet","order":["b","a"],"order_at":"2026-12-18T11:00:00Z"}}"#
        let first = Scripted(["feed.order": ok])
        let set = try await HerdrClient(transport: first).feedOrder(source: "fleet", order: ["b", "a"], base: nil)
        XCTAssertEqual(set.orderAt, "2026-12-18T11:00:00Z")
        XCTAssertEqual(first.calls[0].1 as NSDictionary, ["source": "fleet", "order": ["b", "a"], "shown_none": true])
        let next = Scripted(["feed.order": Self.failure("feed_order_changed")])
        do {
            _ = try await HerdrClient(transport: next).feedOrder(source: "fleet", order: ["a", "b"], base: set)
            XCTFail("set over another device's order")
        } catch HerdrClient.FeedFeatureError.orderChanged {}
        XCTAssertEqual(next.calls[0].1 as NSDictionary, ["source": "fleet", "order": ["a", "b"], "base_order_at": "2026-12-18T11:00:00Z"])
        let created = Scripted(["feed.create": #"{"id":"1","result":{"type":"feed_created","request":{"request":"r1","source":"fleet","title":"T","body":"B","at":"2026-12-18T11:00:00Z"}}}"#])
        let request = try await HerdrClient(transport: created).feedCreate(source: "fleet", title: "T", body: "B")
        XCTAssertEqual(request.request, "r1")
        XCTAssertEqual(created.calls[0].1 as NSDictionary, ["source": "fleet", "title": "T", "body": "B"])
    }
    // MARK: - (B) the owner's images

    func testAnAnswersImagesAndTokenAreReadAndAMalformedOneNeverLosesTheAnswer() throws {
        let sha = String(repeating: "a", count: 64)
        let reply = #"{"text":"ok","at":"2026-12-18T10:00:00Z","answer":"tok1","images":[{"sha256":"\#(sha)","mime":"image/png","size":10,"name":"a.png","path":"/x/a.png"},{"sha256":1}]}"#
        let entry = try FeedCards.entry(file("q-a", #"{"title":"t"}"#, reply: reply))
        XCTAssertEqual(entry.reply?.answer, "tok1")
        XCTAssertEqual(entry.reply?.images?.map(\.sha256), [sha])
        XCTAssertEqual(try FeedCards.entry(file("q-b", #"{"title":"t"}"#, reply: #"{"text":"ok","images":7}"#)).reply?.text, "ok")
    }

    func testImagesAreStagedThenSentWithTheAnswerMessageAndRequest() async throws {
        let staged = Scripted(["feed.upload_chunk": #"{"id":"1","result":{"type":"feed_uploaded","upload_id":"u","size":3}}"#])
        let client = HerdrClient(transport: staged)
        let id = try await client.feedUploadImage(Data([1, 2, 3]))
        XCTAssertEqual(staged.calls.map(\.0), ["feed.upload_chunk"])
        XCTAssertEqual(staged.calls[0].1["upload_id"] as? String, id)
        XCTAssertEqual(staged.calls[0].1["offset"] as? Int, 0)
        let old = Scripted(["feed.upload_chunk": Self.failure("unknown_method")])
        do {
            _ = try await HerdrClient(transport: old).feedUploadImage(Data([1]))
            XCTFail("staged an image on a herdr without owner images")
        } catch HerdrClient.FeedFeatureError.unsupported {}

        let sha = String(repeating: "b", count: 64)
        let kept = #"{"id":"1","result":{"type":"feed_act","output":null,"images":[{"sha256":"\#(sha)","mime":"image/png","size":3,"name":"a.png"}]}}"#
        let act = Scripted(["feed.act_shown": kept])
        let ref = HerdrClient.FeedImageRef(uploadID: "u1", name: "a.png")
        let answered = try await HerdrClient(transport: act).feedAnswer(source: "s", id: "q", generation: "g", revision: "r",
                                                                        action: nil, text: "see", images: [ref])
        XCTAssertEqual(answered.images?.map(\.sha256), [sha])
        XCTAssertEqual(act.calls[0].1["images"] as? [[String: String]], [["upload_id": "u1", "name": "a.png"]])
        let plain = Scripted([:])
        let none = try await HerdrClient(transport: plain).feedAnswer(source: "s", id: "q", generation: nil, action: "ok", text: nil)
        XCTAssertNil(none.images, "a herdr that keeps no images says none")
        XCTAssertNil(plain.calls[0].1["images"], "no images, no field")

        let talk = Scripted(["feed.discuss": #"{"id":"1","result":{"type":"feed_discussed","message":{"source":"s","id":"q","message":"m","at":"2026-12-18T10:00:00Z","text":"x"}}}"#,
                             "feed.create": #"{"id":"1","result":{"type":"feed_created","request":{"request":"r","source":"s","title":"T","at":"2026-12-18T10:00:00Z","images":[{"sha256":"\#(sha)","mime":"image/png","size":3,"name":"a.png"}]}}}"#])
        let talker = HerdrClient(transport: talk)
        _ = try await talker.feedDiscuss(source: "s", id: "q", text: "x", generation: nil, images: [ref])
        let request = try await talker.feedCreate(source: "s", title: "T", body: "", images: [ref])
        XCTAssertEqual(request.images?.count, 1)
        XCTAssertEqual(talk.calls.map { $0.1["images"] as? [[String: String]] }, [[["upload_id": "u1", "name": "a.png"]], [["upload_id": "u1", "name": "a.png"]]])
    }
}
