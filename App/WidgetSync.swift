import Foundation
import WidgetKit
import HerdrKit

/// Keeps the home-screen widgets' snapshot (`WidgetSnapshot`) in step with the machine. Usage,
/// APM and cards come from one `accounts.list` answer (`MachineNumbers`), whoever asked: the
/// app's roster poll while it is open, or the widget's own refresh (`WidgetRefresh`) while it
/// is not. Compiled into the app and the widget extension.
@MainActor
enum WidgetSync {
    /// One `accounts.list` answer from the machine at `hostKey` (the home's `host:port#session`).
    /// `liveAPM` is the Live Activity's figure, fresher than a poll while an activity runs.
    static func update(_ numbers: MachineNumbers, hostKey: String, liveAPM: Double? = nil, reload: Bool = true) {
        let usage = accountUsage(accounts: numbers.accounts).map {
            WidgetSnapshot.Usage(provider: $0.provider, name: $0.name, remainingPercent: $0.remainingPercent,
                                 window: $0.window, resetsAt: $0.resetsAt)
        }
        write(reload: reload) {
            // nil = no server measured it in the last minute: show "–", never an old figure.
            $0.apm = liveAPM ?? numbers.apm
            // accounts.list can lag the first agent list; keep the last usage until it lands.
            if !usage.isEmpty { $0.usage = usage }
            if let cards = numbers.pendingCards { $0.pendingCards = cards }
            if !hostKey.isEmpty { $0.hostKey = hostKey }
        }
    }

    /// The Feed's side: cards waiting for the owner, as the Live Activity counts them.
    static func update(pendingCards: Int) {
        write(reload: true, stamp: false) { $0.pendingCards = pendingCards }
    }

    /// `stamp`: whether this write counts as fresh numbers (the widget's "updated" time).
    private static func write(reload: Bool, stamp: Bool = true, _ change: (inout WidgetSnapshot) -> Void) {
        let previous = WidgetSnapshot.load()
        var snapshot = previous ?? WidgetSnapshot(apm: nil, usage: [], pendingCards: nil, updatedAt: Date())
        change(&snapshot)
        if stamp { snapshot.updatedAt = Date() }
        // The "updated" time is on screen, so a minute that moved is a change too.
        let unchanged = snapshot.sameContent(as: previous)
            && Calendar.current.isDate(snapshot.updatedAt, equalTo: previous?.updatedAt ?? .distantPast, toGranularity: .minute)
        if unchanged { return }
        snapshot.save()
        if reload { WidgetCenter.shared.reloadAllTimelines() }
    }
}
