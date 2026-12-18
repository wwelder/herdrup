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

    func testAMachinesCardCountIsOnlyReplacedByANewerReading() {
        var snapshot = WidgetSnapshot(apm: nil, usage: [], pendingCards: nil, updatedAt: now)
        // Nothing counted yet: the widget's own reading has no part to replace.
        XCTAssertFalse(snapshot.setPending(on: "r2", 1, readAt: now))

        // The Feed counted 5: 3 on r2, 1 on mini, and one more from a cache it has no machine for.
        snapshot.setPending(total: 5, byMachine: ["r2": (3, now), "mini": (1, now)])
        XCTAssertEqual(snapshot.pendingCards, 5)

        // Two widget refreshes of r2 answer out of order: the later reading stands.
        XCTAssertTrue(snapshot.setPending(on: "r2", 1, readAt: now.addingTimeInterval(60)))
        XCTAssertFalse(snapshot.setPending(on: "r2", 2, readAt: now.addingTimeInterval(30)))
        XCTAssertEqual(snapshot.pendingCards, 3)
        XCTAssertEqual(snapshot.pendingByMachine, ["r2": 1, "mini": 1])

        // The Feed writes again from what it read before that refresh (an answer given on mini
        // meanwhile): r2 keeps the widget's newer count, mini takes the Feed's.
        snapshot.setPending(total: 4, byMachine: ["r2": (3, now), "mini": (0, now.addingTimeInterval(90))])
        XCTAssertEqual(snapshot.pendingCards, 2)
        XCTAssertEqual(snapshot.pendingByMachine, ["r2": 1, "mini": 0])

        // A fresh load of r2 by the Feed is newer than the widget's reading, and wins.
        snapshot.setPending(total: 2, byMachine: ["r2": (2, now.addingTimeInterval(120)), "mini": (0, now.addingTimeInterval(120))])
        XCTAssertEqual(snapshot.pendingCards, 2)
        XCTAssertFalse(snapshot.setPending(on: "r2", 9, readAt: now.addingTimeInterval(100)))
    }

    /// A device whose app shows a machine without `[[accounts]]` (it only federates the
    /// others) must not empty the usage another machine reported.
    func testAMachineWithoutAccountsDoesNotTakeTheUsageAway() {
        let usage = [WidgetSnapshot.Usage(provider: "claude", name: "Claude a", remainingPercent: 60,
                                          window: "5h", resetsAt: nil)]
        var snapshot = WidgetSnapshot(apm: 2, usage: usage, pendingCards: nil, updatedAt: now)
        snapshot.machine = "me@accounts:22#work"

        // The machine with no accounts answers a minute later: the usage stays.
        XCTAssertFalse(snapshot.isReplaced(by: [], from: "me@fleet:22", readAt: now.addingTimeInterval(60)))
        // Once the usage is stale, the machine on screen takes over.
        XCTAssertTrue(snapshot.isReplaced(by: [], from: "me@fleet:22",
                                          readAt: now.addingTimeInterval(WidgetSnapshot.staleAfter)))
        // The same machine reporting no usage any more is believed at once.
        XCTAssertTrue(snapshot.isReplaced(by: [], from: "me@accounts:22#work", readAt: now.addingTimeInterval(60)))
        // Another machine that reports usage replaces it, as before.
        XCTAssertTrue(snapshot.isReplaced(by: usage, from: "me@fleet:22", readAt: now.addingTimeInterval(60)))
        // An older answer never does.
        XCTAssertFalse(snapshot.isReplaced(by: usage, from: "me@fleet:22", readAt: now.addingTimeInterval(-1)))

        // The other way round: the machine on screen saved its empty answer after the look
        // at the machine with accounts began. That machine's usage still lands.
        var empty = WidgetSnapshot(apm: 2, usage: [], pendingCards: nil, updatedAt: now)
        empty.machine = "me@fleet:22"
        XCTAssertTrue(empty.isReplaced(by: usage, from: "me@accounts:22#work", readAt: now.addingTimeInterval(-3)))
        // An older empty answer from the same machine still loses to a newer one.
        XCTAssertFalse(empty.isReplaced(by: [], from: "me@fleet:22", readAt: now.addingTimeInterval(-3)))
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
}
