import Foundation
import WidgetKit
import HerdrKit

/// Keeps the home-screen widgets' snapshot (`WidgetSnapshot`) in step with the machine. Usage and
/// APM come from one `accounts.list` answer (`MachineNumbers`), whoever asked: the app's roster
/// poll while it is open, or the widget's own refresh (`WidgetRefresh`) while it is not. The card
/// count stays the Feed's (`update(pendingCards:)`): it covers the machines the Feed reads, which
/// one machine's answer does not. Compiled into the app and the widget extension.
@MainActor
enum WidgetSync {
    /// One `accounts.list` answer, read at `readAt` from `machine` (`SessionChoice.widgetKey`).
    /// `liveAPM` is the Live Activity's figure, fresher than a poll while an activity runs.
    static func update(_ numbers: MachineNumbers, readAt: Date, machine: String, liveAPM: Double? = nil,
                       reload: Bool = true) {
        let usage = accountUsage(accounts: numbers.accounts).map {
            WidgetSnapshot.Usage(provider: $0.provider, name: $0.name, remainingPercent: $0.remainingPercent,
                                 window: $0.window, resetsAt: $0.resetsAt)
        }
        write(reload: reload) {
            // nil = no server measured it in the last minute: show "–", never an old figure.
            $0.apm = liveAPM ?? numbers.apm
            // accounts.list can lag the first agent list; keep the last usage until it lands.
            if !usage.isEmpty { $0.usage = usage }
            if !machine.isEmpty { $0.machine = machine }
            // The time the answer was read, not now: a cached answer republished must not look fresh.
            $0.updatedAt = readAt
        }
    }

    /// The Feed's side: cards waiting for the owner, as the Live Activity counts them.
    static func update(pendingCards: Int) {
        write(reload: true) { $0.pendingCards = pendingCards }
    }

    private static func write(reload: Bool, _ change: (inout WidgetSnapshot) -> Void) {
        let previous = WidgetSnapshot.load()
        var snapshot = previous ?? WidgetSnapshot(apm: nil, usage: [], pendingCards: nil, updatedAt: .distantPast)
        change(&snapshot)
        // The read time is on screen, so it is part of what changed.
        if previous == snapshot { return }
        snapshot.save()
        if reload { WidgetCenter.shared.reloadAllTimelines() }
    }
}
