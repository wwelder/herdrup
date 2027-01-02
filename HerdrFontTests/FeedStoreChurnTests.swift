import Combine
import HerdrKit
import XCTest
@testable import Herdr

/// The Feed and an open card redraw on every publish of `FeedStore`. A reading that changes
/// nothing (the 2 s reading while a reply is awaited, mostly) must publish nothing, and the
/// threads they read are kept between redraws but follow what they are built from.
@MainActor
final class FeedStoreChurnTests: XCTestCase {
    func testAnUnchangedReadingPublishesNothingAndAMessageReachesItsThread() async throws {
        setenv("HERDR_SCREENSHOT_MOCK", "feed", 1)
        defer { unsetenv("HERDR_SCREENSHOT_MOCK") }
        let store = FeedStore.shared
        await store.load()
        XCTAssertFalse(store.threads.isEmpty)

        var published = 0
        let watch = store.objectWillChange.sink { published += 1 }
        await store.load()
        await store.load()
        watch.cancel()
        XCTAssertEqual(published, 0, "a reading that changes nothing redraws nothing")

        // Once a minute it does, for the ages and deadlines on screen.
        store.clockDrawn = Date(timeIntervalSinceNow: -61)
        let ticked = store.objectWillChange.sink { published += 1 }
        await store.load()
        await store.load()
        ticked.cancel()
        XCTAssertEqual(published, 1, "the clock redraws the Feed once a minute")
        published = 0

        // A tapped link waits for the reading after it: that one is published, once.
        let link = store.link(.init(card: "fleet/q-release", generation: "g2"))
        XCTAssertFalse(store.hasRead(since: link))
        let waited = store.objectWillChange.sink { published += 1 }
        await store.load()
        await store.load()
        waited.cancel()
        XCTAssertTrue(store.hasRead(since: link))
        XCTAssertEqual(published, 1, "the page of a tapped link is told its reading ended")

        let card = try XCTUnwrap(store.threads.map(\.head).first { store.takesDiscussion($0) })
        let before = store.messages(try XCTUnwrap(store.thread(card))).count
        let sent = await store.discuss(card, text: "churn test")
        XCTAssertTrue(sent)
        let thread = try XCTUnwrap(store.thread(card))
        XCTAssertEqual(store.messages(thread).count, before + 1, "a message sent drops the kept threads")
        XCTAssertEqual(store.messages(thread).last?.text, "churn test")

        // A search already answered follows what is said after it.
        store.find("afterwards")
        for _ in 0..<50 where store.found == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.found, [])
        let said = await store.discuss(card, text: "said afterwards")
        XCTAssertTrue(said)
        for _ in 0..<50 where store.found?.isEmpty != false { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.found, [thread.key])
        store.find("")
        XCTAssertEqual(store.threads.first { $0.key == thread.key }?.updatedAt, thread.updatedAt)

        // A new card no source has taken on takes a follow-up too; so does an answered card
        // whose receipt is still to come.
        let created = await store.create(on: FeedMock.machine, source: "fleet", title: "New", body: "")
        XCTAssertTrue(created)
        let request = try XCTUnwrap(store.entries.first { $0.request != nil })
        XCTAssertTrue(store.takesDiscussion(request))
        let followed = await store.discuss(request, text: "one more thing")
        XCTAssertTrue(followed)
        XCTAssertEqual(store.messages(try XCTUnwrap(store.thread(request))).map(\.text), ["one more thing"])
        let answered = store.entries.filter { $0.state == .answeredWaiting && $0.question?.generation != nil }
        XCTAssertFalse(answered.isEmpty, "the fixture has no answered card that waits for its receipt")
        for card in answered { XCTAssertTrue(store.takesDiscussion(card), card.id) }
    }
}
