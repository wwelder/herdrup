import Foundation
import WidgetKit
import HerdrKit

/// Keeps the home-screen widgets' snapshot (`WidgetSnapshot`) in step with the machine. Usage and
/// APM are exactly one `accounts.list` answer (`MachineNumbers`) and the time it was read, whoever
/// asked: the app's roster poll while it is open, or the widget's own refresh (`WidgetRefresh`)
/// while it is not. Nothing from an earlier answer or another source is carried over, so the time
/// on the widget is the age of every number beside it. The card count stays the Feed's
/// (`update(pendingCards:)`): it covers the machines the Feed reads, which one answer does not.
///
/// The app and the widget extension both write, from different processes: every write runs
/// under one file lock in the app group, and the answer read last wins.
/// Compiled into the app and the widget extension.
@MainActor
enum WidgetSync {
    /// One `accounts.list` answer from `machine` (`SessionChoice.widgetKey`), read at `readAt`.
    /// Dropped if a newer answer is already saved, or, with `onlyFor`, if the snapshot has since
    /// moved to another machine. Returns the snapshot as saved.
    @discardableResult
    static func update(_ numbers: MachineNumbers, readAt: Date, machine: String, onlyFor expected: String? = nil,
                       reload: Bool = true) -> WidgetSnapshot? {
        let usage = accountUsage(accounts: numbers.accounts).map {
            WidgetSnapshot.Usage(provider: $0.provider, name: $0.name, remainingPercent: $0.remainingPercent,
                                 window: $0.window, resetsAt: $0.resetsAt)
        }
        return write(reload: reload) {
            if let saved = $0.machine, let expected, saved != expected { return false }
            guard readAt > $0.updatedAt else { return false }
            $0.apm = numbers.apm   // nil = no server measured it in the last minute: "–"
            $0.usage = usage
            $0.machine = machine.isEmpty ? $0.machine : machine
            $0.updatedAt = readAt
            return true
        }
    }

    /// The Feed's side: cards waiting for the owner, as the Live Activity counts them.
    static func update(pendingCards: Int) {
        write(reload: true) {
            $0.pendingCards = pendingCards
            return true
        }
    }

    /// Loads, changes and saves under the lock; `change` returns false to leave it as it is.
    @discardableResult
    private static func write(reload: Bool, _ change: (inout WidgetSnapshot) -> Bool) -> WidgetSnapshot? {
        let result: (WidgetSnapshot?, Bool)? = locked {
            let previous = WidgetSnapshot.load()
            var snapshot = previous ?? WidgetSnapshot(apm: nil, usage: [], pendingCards: nil, updatedAt: .distantPast)
            guard change(&snapshot), snapshot != previous else { return (previous, false) }
            snapshot.save()
            return (snapshot, true)
        }
        // Lock busy past its bound: this write is skipped; the next poll or reload writes again.
        guard let (saved, changed) = result else { return WidgetSnapshot.load() }
        if changed, reload { WidgetCenter.shared.reloadAllTimelines() }
        return saved
    }

    /// `flock` on a file in the app group, shared by the app and the widget extension. Waits at most
    /// half a second (the holder only loads and saves), so neither side can hang on the other.
    // ponytail: UserDefaults reaches the other process through cfprefsd, not synchronously under
    // this lock; a file read and written under it would close that window if it ever matters.
    private static func locked<T>(_ body: () -> T) -> T? {
        guard let dir = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: WidgetSnapshot.appGroup)
        else { return body() }
        let fd = open(dir.appendingPathComponent("widget-snapshot.lock").path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return body() }
        defer { close(fd) }   // closing releases the lock
        for _ in 0..<20 {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return body() }
            usleep(25_000)
        }
        return nil
    }
}
