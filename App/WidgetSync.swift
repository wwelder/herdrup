import Foundation
import WidgetKit
import HerdrKit

/// Keeps the home-screen widgets' snapshot (`WidgetSnapshot`) in step with what the app sees,
/// and reloads the widgets when it changes. While the app is closed, the notification service
/// extension updates the pending-card count from herdr's new-card pushes instead.
@MainActor
enum WidgetSync {
    /// The roster's side: every account's usage and the host APM.
    static func update(accounts: [CredentialAccount], apm: Double?) {
        let usage = accountUsage(accounts: accounts).map {
            WidgetSnapshot.Usage(provider: $0.provider, name: $0.name, remainingPercent: $0.remainingPercent,
                                 window: $0.window, resetsAt: $0.resetsAt)
        }
        write {
            $0.apm = apm ?? $0.apm
            // accounts.list can lag the first agent list; keep the last usage until it lands.
            if !usage.isEmpty { $0.usage = usage }
        }
    }

    /// The Feed's side: cards waiting for the owner, as the Live Activity counts them.
    static func update(pendingCards: Int) {
        write { $0.pendingCards = pendingCards }
    }

    private static func write(_ change: (inout WidgetSnapshot) -> Void) {
        let previous = WidgetSnapshot.load()
        var snapshot = previous ?? WidgetSnapshot(apm: nil, usage: [], pendingCards: nil, updatedAt: Date())
        change(&snapshot)
        snapshot.updatedAt = Date()
        if snapshot.sameContent(as: previous) { return }
        snapshot.save()
        WidgetCenter.shared.reloadAllTimelines()
    }
}
