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
        let usage = WidgetSnapshot.Usage(provider: "codex", name: nil, remainingPercent: 50, window: "weekly",
                                         resetsAt: now.addingTimeInterval(9.5 * 3600))
        XCTAssertEqual(usage.resetTag(now: now), "/9h")
    }

    func testAccountsGroupByProvider() {
        func u(_ provider: String, _ name: String?, left: Double) -> WidgetSnapshot.Usage {
            .init(provider: provider, name: name, remainingPercent: left, window: "weekly", resetsAt: nil)
        }
        let snapshot = WidgetSnapshot(apm: nil, usage: [
            u("claude", "Claude qi", left: 58), u("claude", "Claude sd", left: 84), u("codex", "Codex qi", left: 66),
            u("claude", "Claude bo", left: 99), u("agy", "agy qi", left: 93), u("codex", nil, left: 96),
        ], pendingCards: nil, updatedAt: now)
        let rows = snapshot.usageByProvider
        XCTAssertEqual(rows.map(\.provider), ["claude", "codex", "agy"])
        XCTAssertEqual(rows[0].accounts.map(\.shortName), ["qi", "sd", "bo"])
        XCTAssertEqual(rows[1].accounts.map(\.shortName), ["qi", "Codex"], "an unnamed account keeps its title")
        XCTAssertEqual(rows[2].accounts.first?.providerTitle, "agy")
        XCTAssertEqual(rows[1].accounts.first?.providerTitle, "Codex")
        XCTAssertEqual(rows.map { $0.accounts[0].providerTag }, ["cl", "cx", "agy"])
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
