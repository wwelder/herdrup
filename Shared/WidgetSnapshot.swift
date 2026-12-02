import Foundation

/// What the home-screen widgets show. It is saved in the app group by whoever saw the machine
/// last: the app, from its accounts, APM and Feed, or the notification service extension,
/// from a new-card push that arrived while the app was closed. A widget cannot reach the
/// machine itself, so this is all it has.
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
    /// Feed cards waiting for the owner (the Live Activity's count); nil until first counted.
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

    /// Fold in a new-card push from herdr, received while the app may be closed: its
    /// `pending_cards` is the machine's count of cards waiting. Nil when the push carries
    /// no count (any other push, or an older herdr).
    static func applying(push payload: [AnyHashable: Any], to current: WidgetSnapshot?,
                         now: Date) -> WidgetSnapshot? {
        guard payload["feed"] != nil, let pending = payload["pending_cards"] as? Int else { return nil }
        var next = current ?? WidgetSnapshot(apm: nil, usage: [], pendingCards: nil, updatedAt: now)
        next.pendingCards = pending
        next.updatedAt = now
        return next
    }
}
