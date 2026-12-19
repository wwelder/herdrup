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

        let card = try XCTUnwrap(store.threads.map(\.head).first { store.takesDiscussion($0) })
        let before = store.messages(try XCTUnwrap(store.thread(card))).count
        let sent = await store.discuss(card, text: "churn test")
        XCTAssertTrue(sent)
        let thread = try XCTUnwrap(store.thread(card))
        XCTAssertEqual(store.messages(thread).count, before + 1, "a message sent drops the kept threads")
        XCTAssertEqual(store.messages(thread).last?.text, "churn test")
        XCTAssertEqual(store.threads.first { $0.key == thread.key }?.updatedAt, thread.updatedAt)
    }
}
