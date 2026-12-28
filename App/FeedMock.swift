#if DEBUG
import Foundation
import HerdrKit

/// The Unified Feed over a fixed `feed.list` (`HERDR_SCREENSHOT_MOCK=feed`): one card in each
/// bucket, a re-opened card with its kept first round, a scheduled wait, a settled thread with
/// history, and an owner's message with its reply. No machine is dialled.
enum FeedMock {
    static let machine = "mock-machine"

    static var listing: HerdrClient.FeedListing? {
        guard ScreenshotMock.mode == .feed else { return nil }
        return try? JSONDecoder().decode(HerdrClient.FeedListing.self, from: Data(fixture(now: Date()).utf8))
    }

    private static func fixture(now: Date) -> String {
        func at(_ minutesAgo: Double) -> String {
            ISO8601DateFormatter().string(from: now.addingTimeInterval(-minutesAgo * 60))
        }
        func card(_ fields: [String: Any]) -> String {
            String(decoding: try! JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]), as: UTF8.self)
        }
        let ok = [["id": "ok", "label": "批准"], ["id": "no", "label": "不要", "role": "destructive"]]
        let cards: [[String: Any]] = [
            ["source": "fleet", "id": "q-release", "state": "unanswered", "read": false,
             "question": ["source": "fleet", "id": "q-release", "generation": "g2"],
             "card": card(["title": "第2轮｜Ship HerdrUp 1.9 to TestFlight?", "date": at(12), "actions": ok,
                           "body": "**第2轮** · 接着 12/17 的决定（你回答：「好了」）\n\n### 新进展\n- Mac Catalyst build green\n- 设计稿（已附 6 张图 + 交互页 http://localhost:8653/），底层也已跑通",
                           "work": ["state": "moving", "priority": 1, "progress": "iOS + Mac builds green", "progress_at": at(30),
                                    "agent": "host:main/w12"]]),
             "history": [["at": at(300), "kind": "merged", "text": "herdrup PR #80 merged", "by": "w12"],
                         ["at": at(40), "kind": "note", "text": "Because the Mac build needed signing first.", "by": "orchestrator", "re": "msg-1"]]],
            ["source": "fleet", "id": "q-release/ans-1", "state": "done", "read": true,
             "question": ["source": "fleet", "id": "q-release", "generation": "g1"],
             "reply": "{\"action\":\"ok\",\"text\":\"好了\",\"at\":\"\(at(600))\"}",
             "receipt": ["status": "done", "text": "uploaded build 412", "by": "orchestrator", "at": at(560)],
             "card": card(["title": "Ship HerdrUp 1.8 to TestFlight?", "date": at(700), "actions": ok])],
            ["source": "fleet", "id": "q-vendor", "state": "informational", "read": false,
             "card": card(["title": "GPU quota", "work": ["state": "blocked", "priority": 2,
                           "blocked_on": "vendor: ticket #4411", "blocked_since": at(3000), "agent": "host:main/w18"]])],
            ["source": "fleet", "id": "q-wait", "state": "informational", "read": false,
             "card": card(["title": "Welcome extended watch", "work": ["state": "blocked", "priority": 3,
                           "blocked_on": "scheduled", "until": ISO8601DateFormatter().string(from: now.addingTimeInterval(4 * 3600))]])],
            ["source": "fleet", "id": "q-moving", "state": "informational", "read": false,
             "card": card(["title": "Welcome emails", "work": ["state": "moving", "priority": 4,
                           "progress": "187 sent, 186 delivered, 1 bounce", "progress_at": at(20), "eta": "4:25 PM PST",
                           "next": "Extended watch through 4:25 PM PST", "agent": "host:main/w20"]])],
            ["source": "fleet", "id": "q-done", "state": "informational", "read": true,
             "card": card(["title": "Feed card images", "work": ["state": "done", "ended_at": at(90)]]),
             "history": [["at": at(200), "kind": "merged", "text": "herdr #42 merged", "by": "worker"],
                         ["at": at(90), "kind": "validated", "text": "validator PASS on phone and Mac", "by": "orchestrator"]]],
        ]
        let messages: [[String: Any]] = [
            ["source": "fleet", "id": "q-release", "message": "msg-1", "at": at(50), "text": "Why did round 1 wait a day?",
             "generation": "g2"],
        ]
        // A herdr that keeps the owner's orders and requests: + New card is offered.
        return card(["cards": cards, "messages": messages, "orders": [], "requests": []])
    }
}
#endif
