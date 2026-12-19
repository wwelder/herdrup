import XCTest
@testable import HerdrKit

final class FeedSearchTests: XCTestCase {
    private let now = FeedCards.parseDate("2026-12-18T12:00:00Z")!

    private func thread(_ card: String, id: String = "q-a", reply: String? = nil, steps: [FeedStep]? = nil,
                        receipt: FeedReceipt? = nil) throws -> FeedThread {
        let file = FeedCardFile(source: "fleet", id: id, card: card, reply: reply, error: nil, read: false,
                                state: .informational, question: nil, receipt: receipt, steps: steps)
        return try XCTUnwrap(FeedThreads.threads([FeedCards.entry(file, machine: "m1")], at: now).first)
    }

    func testEveryFieldAndWordCounts() throws {
        let t = try thread(#"{"title":"Redis 稳定性研究","body":"Reconnect storms on mobile","actions":[{"id":"ok","label":"批准"}],"work":{"state":"blocked","blocked_on":"vendor: ticket #4411","agent":"host:main/w18","next":"Café rollout"}}"#,
                           reply: #"{"action":"ok","text":"ship it","at":"2026-12-18T10:00:00Z"}"#,
                           steps: [FeedStep(at: "2026-12-18T10:30:00Z", kind: "merged", text: "PR #80 merged", by: "w12")],
                           receipt: FeedReceipt(text: "uploaded build 412", by: "orchestrator", at: "2026-12-18T11:00:00Z"))
        for query in ["redis", "稳定", "redis mobile", "  MOBILE   稳定性 ", "4411", "w18", "cafe", "ship", "批准",
                      "merged", "w12", "build 412", "q-a", "fleet", "ｒｅｄｉｓ", ""] {
            XCTAssertTrue(FeedSearch.matches(t, query: query), query)
        }
        for query in ["redis desktop", "kafka", "稳定 kafka"] {
            XCTAssertFalse(FeedSearch.matches(t, query: query), query)
        }
    }

    func testMessagesAndRequestsAreSearched() throws {
        let t = try thread(#"{"title":"t"}"#)
        let message = FeedMessage(source: "fleet", id: "q-a", message: "m", at: "2026-12-18T11:00:00Z", text: "为什么等了一天？")
        XCTAssertFalse(FeedSearch.matches(t, query: "一天"))
        XCTAssertTrue(FeedSearch.matches(t, messages: [message], query: "一天"))
        let request = FeedRequest(request: "r1", source: "lab", title: "Redis 稳定性", body: "reconnects", at: "2026-12-18T11:59:00Z")
        let card = try XCTUnwrap(FeedThreads.threads(FeedThreads.waitingRequests([request], cards: [], machine: "m1", at: now), at: now).first)
        XCTAssertTrue(FeedSearch.matches(card, query: "lab reconnects 稳定"))
    }
}
