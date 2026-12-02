import XCTest
@testable import AgentActivityState

/// The home-screen widgets' snapshot: where a tap goes, what an older build's snapshot decodes
/// to, and the reset text.
final class WidgetSnapshotTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_793_620_800)

    func testTapOpensTheFeed() {
        let snapshot = WidgetSnapshot(apm: 1, usage: [], pendingCards: 2, updatedAt: now)
        XCTAssertEqual(AgentActivityDeepLink.feedCard(from: snapshot.tapURL), "")
    }

    func testAnOlderBuildsSnapshotStillDecodes() throws {
        let old = #"{"host":"r2","apm":3.5,"running":2,"blocked":1,"updatedAt":0,"#
            + #""usage":[{"provider":"claude","remainingPercent":62,"window":"5h"}],"#
            + #""ask":{"agent":"jarvis","paneID":"w1:p1","since":0}}"#
        let snapshot = try JSONDecoder().decode(WidgetSnapshot.self, from: Data(old.utf8))
        XCTAssertEqual(snapshot.apm, 3.5)
        XCTAssertNil(snapshot.pendingCards)
        XCTAssertEqual(snapshot.usage.first?.title, "Claude")
        XCTAssertEqual(snapshot.usage.first?.usedPercent, 38)
    }

    func testResetTextUsesOneUnit() {
        func text(_ seconds: TimeInterval?) -> String? {
            WidgetSnapshot.Usage(provider: "codex", name: nil, remainingPercent: 50, window: "weekly",
                                 resetsAt: seconds.map { now.addingTimeInterval($0) }).resetText(now: now)
        }
        XCTAssertEqual(text(20), "1m")
        XCTAssertEqual(text(45 * 60), "45m")
        XCTAssertEqual(text(5 * 3600 + 59 * 60), "5h")
        XCTAssertEqual(text(1.3 * 86_400), "1.3d")
        XCTAssertEqual(text(3 * 86_400 + 3600), "3.0d")
        XCTAssertNil(text(-1), "already reset")
        XCTAssertNil(text(nil))
    }

    func testSameContentIgnoresOnlyTheTimestamp() {
        let a = WidgetSnapshot(apm: 1, usage: [], pendingCards: 0, updatedAt: now)
        var b = a
        b.updatedAt = now.addingTimeInterval(60)
        XCTAssertTrue(a.sameContent(as: b))
        b.pendingCards = 1
        XCTAssertFalse(a.sameContent(as: b))
        XCTAssertFalse(a.sameContent(as: nil))
    }
}
