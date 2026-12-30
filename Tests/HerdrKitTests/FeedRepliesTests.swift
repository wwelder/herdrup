import XCTest
@testable import HerdrKit

/// "新回复" and the order by newest event.
final class FeedRepliesTests: XCTestCase {
    private let now = FeedCards.parseDate("2026-12-30T12:00:00Z")!

    private func at(_ minutesAgo: Double) -> String {
        ISO8601DateFormatter().string(from: now.addingTimeInterval(-minutesAgo * 60))
    }

    private func reply(_ minutesAgo: Double, by: String = "orchestrator", re: String? = "m1", kind: String = "reply") -> FeedStep {
        FeedStep(at: at(minutesAgo), kind: kind, text: "a", by: by, re: re)
    }

    private func entry(_ id: String, date: Double? = nil, work: String? = nil, steps: [FeedStep] = []) throws -> FeedEntry {
        let fields = [#""title":"t""#, date.map { #""date":"\#(at($0))""# }, work.map { #""work":\#($0)"# }]
        return try FeedCards.entry(FeedCardFile(source: "fleet", id: id, card: "{" + fields.compactMap { $0 }.joined(separator: ",") + "}",
                                                reply: nil, error: nil, read: true, state: .informational, question: nil,
                                                receipt: nil, steps: steps), machine: "m1")
    }

    private func thread(_ steps: [FeedStep], id: String = "q") throws -> FeedThread {
        try XCTUnwrap(FeedThreads.threads([entry(id, steps: steps)], at: now).first)
    }

    func testAReplyLightsTheCardUntilSeenAndALaterOneLightsItAgain() throws {
        var seen = FeedRepliesSeen(since: now.addingTimeInterval(-3600))
        XCTAssertEqual(seen.new(try thread([])), 0)
        XCTAssertEqual(seen.new(try thread([reply(90)])), 0, "a reply from before this device kept track is not new")
        let one = try thread([reply(90), reply(30)])
        XCTAssertEqual(seen.new(one), 1)
        seen.see(one)
        XCTAssertEqual(seen.new(one), 0)
        // Across a relaunch.
        seen = try JSONDecoder().decode(FeedRepliesSeen.self, from: JSONEncoder().encode(seen))
        XCTAssertEqual(seen.new(one), 0)
        XCTAssertEqual(seen.new(try thread([reply(90), reply(30), reply(5), reply(4, by: "side-reply")])), 2)
        // Another card's replies are its own.
        XCTAssertEqual(seen.new(try thread([reply(30)], id: "other")), 1)
    }

    func testOnlyRepliesToTheOwnerCount() throws {
        let seen = FeedRepliesSeen(since: .distantPast)
        XCTAssertEqual(seen.new(try thread([reply(5, re: nil, kind: "progress"), reply(4, re: nil, kind: "merged"),
                                            reply(3, by: "owner")])), 0)
        XCTAssertEqual(seen.new(try thread([reply(5, re: nil), reply(4, kind: "note")])), 2)
        XCTAssertEqual(seen.new(try thread([FeedStep(at: "soon", kind: "reply", re: "m1")])), 0)
        // The same step in two rounds' histories is one reply.
        let rounds = try [entry("q", steps: [reply(5)]), entry("q/a", steps: [reply(5)])]
        XCTAssertEqual(seen.new(try XCTUnwrap(FeedThreads.threads(rounds, at: now).first)), 1)
    }

    func testABucketGoesByTheNewestOfEveryEvent() throws {
        func moving(_ progress: Double) -> String { #"{"state":"moving","priority":1,"progress_at":"\#(at(progress))"}"# }
        let entries = try [
            entry("progress", work: moving(40)),
            entry("published", date: 20, work: moving(600)),
            entry("replied", date: 900, work: moving(600), steps: [reply(10)]),
            entry("asked", work: moving(600)),
            // One order stamps every card of its source: not an event.
            entry("ordered", work: #"{"state":"moving","progress_at":"\#(at(50))","order_at":"\#(at(1))"}"#),
        ]
        let message = FeedMessage(source: "fleet", id: "asked", message: "m", at: at(30), text: "why?")
        let order = FeedThreads.threads(entries, messages: [FeedThreads.key(machine: "m1", source: "fleet", id: "asked"): [message]],
                                        at: now)
        XCTAssertEqual(order.map(\.head.cardID), ["replied", "published", "asked", "progress", "ordered"])
    }
}
