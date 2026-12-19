import XCTest
@testable import HerdrKit

/// A message sent from here keeps the Feed's 2 s reading going until its reply lands, or 3 minutes.
final class FeedAwaitingTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func reply(_ re: String) -> FeedStep { FeedStep(at: "2026-12-18T10:00:00Z", kind: "note", text: "ok", re: re) }

    func testNothingSentPollsNot() {
        var awaiting = FeedAwaiting()
        XCTAssertFalse(awaiting.settle(steps: [], now: t0))
    }

    func testPollsUntilTheReplyLands() {
        var awaiting = FeedAwaiting()
        awaiting.add("m1", at: t0)
        XCTAssertTrue(awaiting.settle(steps: [reply("other")], now: t0.addingTimeInterval(2)))
        XCTAssertTrue(awaiting.waits("m1"))
        XCTAssertFalse(awaiting.settle(steps: [reply("m1")], now: t0.addingTimeInterval(14)))
        XCTAssertFalse(awaiting.waits("m1"))
    }

    func testEachMessageWaitsForItsOwnReply() {
        var awaiting = FeedAwaiting()
        awaiting.add("m1", at: t0)
        awaiting.add("m2", at: t0)
        XCTAssertTrue(awaiting.settle(steps: [reply("m1")], now: t0))
        XCTAssertFalse(awaiting.waits("m1"))
        XCTAssertTrue(awaiting.waits("m2"))
    }

    func testStopsAfterThreeMinutes() {
        var awaiting = FeedAwaiting()
        awaiting.add("m1", at: t0)
        XCTAssertTrue(awaiting.settle(steps: [], now: t0.addingTimeInterval(FeedAwaiting.window - 1)))
        XCTAssertFalse(awaiting.settle(steps: [], now: t0.addingTimeInterval(FeedAwaiting.window)))
        XCTAssertFalse(awaiting.waits("m1"))
    }

    func testTokenMatchesByExactBytes() {
        var awaiting = FeedAwaiting()
        awaiting.add("caf\u{E9}", at: t0)
        XCTAssertTrue(awaiting.settle(steps: [reply("cafe\u{301}")], now: t0))
        XCTAssertFalse(awaiting.settle(steps: [reply("caf\u{E9}")], now: t0))
    }
}
