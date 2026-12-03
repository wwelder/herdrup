import Foundation

/// What the home-screen widgets show, saved in the app group: by the app from its accounts,
/// APM and Feed while it is open, and by the widget's own refresh (`WidgetRefresh`) otherwise.
///
/// The pending count is the app's (`FeedStore.pendingCount`, every machine the Feed reads),
/// kept per machine so that the widget's own refresh can replace the part of the one machine
/// it asks. A new-card push carries one machine's count and the phone cannot tell which machine
/// sent it, so the notification service does not touch it.
// ponytail: between the widget's refreshes (15-30 min) the count can lag while the app stays
// closed, and the machines the widget does not ask keep the app's last count.
///
/// Foundation-only, like AgentActivityState.swift beside it, so SwiftPM can test it.
/// A snapshot an older build saved still decodes: removed keys are ignored, added ones are
/// optional.
struct WidgetSnapshot: Codable, Equatable {
    struct Usage: Codable, Equatable {
        /// The account's kind: "claude", "codex", "agy", ...
        var provider: String
        /// The account as the widget names it, e.g. "Claude qi"; nil in an older snapshot.
        var name: String?
        /// Percent left in the account's tightest rate-limit window.
        var remainingPercent: Double
        /// That window's label, e.g. "5h" or "weekly".
        var window: String
        var resetsAt: Date?

        var usedPercent: Double { 100 - remainingPercent }
        var title: String { name ?? provider.capitalized }
        /// The account within its provider: "qi" for "Claude qi" (the whole name otherwise).
        var shortName: String {
            let words = title.split(separator: " ")
            guard words.count > 1, words[0].lowercased() == provider.lowercased() else { return title }
            return words.dropFirst().joined(separator: " ")
        }
        /// The provider as a row label: "Claude", "Codex", "agy".
        var providerTitle: String { provider == "agy" ? "agy" : provider.capitalized }
        /// The provider where a word does not fit (the small widget): "cl", "cx", "agy".
        var providerTag: String {
            switch provider {
            case "claude": return "cl"
            case "codex": return "cx"
            default: return String(provider.prefix(3))
            }
        }

        /// Time to the reset, in one unit: "45m", "5h", "1.3d" (days as `ai-usage` prints them).
        /// Nil when unknown or past.
        func resetText(now: Date) -> String? {
            guard let seconds = resetsAt?.timeIntervalSince(now), seconds > 0 else { return nil }
            if seconds < 3600 { return "\(max(1, Int(seconds / 60)))m" }
            if seconds < 86_400 { return "\(Int(seconds / 3600))h" }
            return String(format: "%.1fd", seconds / 86_400)
        }

        /// The reset as the widget writes it after the percent: "/1.3d", "/9h"; nil when unknown.
        func resetTag(now: Date) -> String? { resetText(now: now).map { "/" + $0 } }
    }

    var apm: Double?
    /// Every account the machine reports usage for.
    var usage: [Usage]
    /// Feed cards waiting for the owner: the sum of `pendingByMachine` once that is known;
    /// nil until first counted.
    var pendingCards: Int?
    /// The same per machine (`user@host:port`), as the app's Feed or the widget's refresh last
    /// read each. Nil in an older snapshot.
    var pendingByMachine: [String: Int]?
    /// When these numbers were last read from the machine; the widget shows it.
    var updatedAt: Date
    /// The machine they came from, `user@host:port#session` (`SessionChoice.widgetKey`): where
    /// the widget's own refresh asks. Nil in an older snapshot.
    var machine: String?

    var apmText: String? { AgentActivityState.apmText(apm) }

    /// The accounts one row per provider, in the machine's order: Claude's, Codex's, agy's.
    var usageByProvider: [(provider: String, accounts: [Usage])] {
        var rows: [(provider: String, accounts: [Usage])] = []
        for account in usage {
            if let i = rows.firstIndex(where: { $0.provider == account.provider }) {
                rows[i].accounts.append(account)
            } else {
                rows.append((account.provider, [account]))
            }
        }
        return rows
    }

    /// A tap opens the Feed, where the pending cards are.
    var tapURL: URL { AgentActivityDeepLink.feedURL(card: nil) }

    static let appGroup = "group.inc.simcast.herdrup"
    private static let key = "widget.snapshot"

    static func load(from defaults: UserDefaults? = UserDefaults(suiteName: appGroup)) -> WidgetSnapshot? {
        guard let data = defaults?.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(WidgetSnapshot.self, from: data)
    }

    func save(to defaults: UserDefaults? = UserDefaults(suiteName: WidgetSnapshot.appGroup)) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults?.set(data, forKey: Self.key)
    }

    /// Numbers older than this are drawn as stale (the "updated" time turns amber).
    static let staleAfter: TimeInterval = 30 * 60
}
