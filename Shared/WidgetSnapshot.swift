import Foundation

/// What the home-screen widgets show, saved in the app group by the app from its accounts, APM
/// and Feed. A widget cannot reach the machine itself, so this is all it has.
///
/// The pending count is only ever the app's (`FeedStore.pendingCount`, every machine the Feed
/// reads). A new-card push carries one machine's count and the phone cannot tell which machine
/// sent it, so the notification service does not touch it.
// ponytail: the count can lag while the app stays closed; herdr naming its machine in the push
// would let the service keep a count per machine.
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

        /// Time to the reset, in one unit: "45m", "5h", "1.3d" (days as `ai-usage` prints them).
        /// Nil when unknown or past.
        func resetText(now: Date) -> String? {
            guard let seconds = resetsAt?.timeIntervalSince(now), seconds > 0 else { return nil }
            if seconds < 3600 { return "\(max(1, Int(seconds / 60)))m" }
            if seconds < 86_400 { return "\(Int(seconds / 3600))h" }
            return String(format: "%.1fd", seconds / 86_400)
        }
    }

    var apm: Double?
    /// Every account the machine reports usage for.
    var usage: [Usage]
    /// Feed cards waiting for the owner, as the app last counted them; nil until first counted.
    var pendingCards: Int?
    var updatedAt: Date

    var apmText: String? { AgentActivityState.apmText(apm) }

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

    /// The same snapshot apart from when it was taken: what decides whether widgets reload.
    func sameContent(as other: WidgetSnapshot?) -> Bool {
        guard var other else { return false }
        other.updatedAt = updatedAt
        return other == self
    }
}
