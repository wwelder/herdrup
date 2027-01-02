#if DEBUG
import Foundation
import HerdrKit

/// The Unified Feed over a fixed `feed.list` (`HERDR_SCREENSHOT_MOCK=feed`): one card in each
/// bucket, a re-opened card with its kept first round, a scheduled wait, a settled thread with
/// history, and an owner's message with its reply. No machine is dialled.
enum FeedMock {
    static let machine = "mock-machine"

    /// Read once: a feed nothing happened to lists the same cards every time.
    private static let fixed = try? JSONDecoder().decode(HerdrClient.FeedListing.self, from: Data(fixture(now: Date()).utf8))

    /// A whole `feed.list` answer to read instead, as JSON (`FeedFrameTests`).
    static var served: Data?
    /// What `feed.older` answers, by where the page starts.
    static var older: ((String?) -> Data)?
    static let tap = Notification.Name("feed.mock.tap")

    static var listing: HerdrClient.FeedListing? { ScreenshotMock.mode == .feed ? fixed : nil }

    /// `HERDR_MOCK_FEED_CARDS=150`: that many more cards, as long as a busy fleet's, to measure
    /// typing and scrolling over a full feed.
    private static func filler(_ count: Int, at: (Double) -> String, card: ([String: Any]) -> String) -> [[String: Any]] {
        (0..<max(count, 0)).map { i in
            let body = (0..<6).map { "### Part \($0)\n\nCard \(i) has **bold**, `code` and https://example.com/\(i)/\($0)，后面是中文说明。\n\n- one item\n- another item with more words in it\n" }.joined(separator: "\n")
            let state = i % 10 == 0 ? "unanswered" : "informational"
            var fields: [String: Any] = ["title": "Filler card \(i): a title as long as most are", "date": at(Double(i * 20 + 100)), "body": body]
            if i % 10 == 0 { fields["actions"] = [["id": "ok", "label": "批准"], ["id": "no", "label": "不要"]] }
            else { fields["work"] = ["state": i % 3 == 0 ? "moving" : "done", "priority": i, "progress": "step \(i)", "progress_at": at(Double(i * 20 + 90))] }
            return ["source": "fleet", "id": "filler-\(i)", "state": state, "read": i % 2 == 0, "card": card(fields),
                    "history": (0..<5).map { ["at": at(Double(i * 20 + 50 + $0)), "kind": "progress", "text": "Step \($0) of card \(i)", "by": "worker"] }]
        }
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
                           "next": "Extended watch through 4:25 PM PST", "agent": "host:main/w20"]]),
             "history": [["at": at(4), "kind": "reply", "text": "One bounce: a mistyped address.", "by": "side-reply", "re": "msg-2"]]],
            ["source": "fleet", "id": "q-index", "state": "informational", "read": true,
             "card": card(["title": "Search index rebuild", "work": ["state": "moving", "priority": 1,
                           "progress": "3 of 8 shards", "progress_at": at(15), "agent": "host:main/w21"]])],
            ["source": "fleet", "id": "q-answered", "state": "answered_waiting", "read": true,
             "question": ["source": "fleet", "id": "q-answered", "generation": "g1"],
             "reply": "{\"action\":\"ok\",\"at\":\"\(at(120))\"}",
             "card": card(["title": "Rotate the relay key?", "date": at(130), "actions": ok])],
            ["source": "fleet", "id": "q-notes", "state": "informational", "read": true,
             "card": card(["title": "Release notes", "date": at(400), "work": ["state": "done", "ended_at": at(390)]]),
             "history": [["at": at(9), "kind": "reply", "text": "Yes, both languages.", "by": "orchestrator", "re": "msg-3"],
                         ["at": at(8), "kind": "reply", "text": "The link is on the card.", "by": "side-reply", "re": "msg-3"]]],
            ["source": "fleet", "id": "q-done", "state": "informational", "read": true,
             "card": card(["title": "Feed card images", "work": ["state": "done", "ended_at": at(90)]]),
             "history": [["at": at(200), "kind": "merged", "text": "herdr #42 merged", "by": "worker"],
                         ["at": at(90), "kind": "validated", "text": "validator PASS on phone and Mac", "by": "orchestrator"]]],
        ]
        let messages: [[String: Any]] = [
            ["source": "fleet", "id": "q-release", "message": "msg-1", "at": at(50), "text": "Why did round 1 wait a day?",
             "generation": "g2"],
            ["source": "fleet", "id": "q-moving", "message": "msg-2", "at": at(6), "text": "Why did one bounce?"],
            ["source": "fleet", "id": "q-notes", "message": "msg-3", "at": at(11), "text": "Are they in both languages?"],
        ]
        // A herdr that keeps the owner's orders and requests: + New card is offered.
        let more = filler(Int(ProcessInfo.processInfo.environment["HERDR_MOCK_FEED_CARDS"] ?? "") ?? 0, at: at, card: card)
        return card(["cards": cards + more, "messages": messages, "orders": [], "requests": []])
    }
}
#endif
