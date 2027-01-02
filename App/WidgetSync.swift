import Foundation
import WidgetKit
import HerdrKit

/// Keeps the home-screen widgets' snapshot (`WidgetSnapshot`) in step with the machine. Usage and
/// APM are exactly one `accounts.list` answer (`MachineNumbers`) and the time it was read, whoever
/// asked: the app's roster poll while it is open, or the widget's own refresh (`WidgetRefresh`)
/// while it is not. When the machine open in the app reports no account usage, the answer is
/// another saved machine's that does (`updateUsage`), APM included. Nothing from an earlier answer or another source is carried over, so the time
/// on the widget is the age of every number beside it. The card count is the Feed's
/// (`update(pendingCards:byMachine:)`): it covers the machines the Feed reads, which one answer
/// does not. While the app is closed the widget's refresh replaces the part of the machine it
/// asked (`update(pendingOn:_:readAt:)`), so cards answered on another device stop counting.
/// Each machine's count carries the time it was read, and an older reading never replaces it.
///
/// The app and the widget extension both write, from different processes: every write runs
/// under one file lock in the app group, and the answer read last wins, but for the usage rule
/// of `WidgetSnapshot.isReplaced`.
/// Compiled into the app and the widget extension.
@MainActor
enum WidgetSync {
    /// One `accounts.list` answer from `machine` (`SessionChoice.widgetKey`), read at `readAt`.
    /// Dropped if `WidgetSnapshot.isReplaced` says so (a newer answer is saved, or this one
    /// would empty the usage another machine reported), or, with `onlyFor`, if the snapshot has
    /// since moved to another machine. Returns the snapshot as saved.
    @discardableResult
    static func update(_ numbers: MachineNumbers, readAt: Date, machine: String, onlyFor expected: String? = nil,
                       reload: Bool = true) -> WidgetSnapshot? {
        let usage = accountUsage(accounts: numbers.accounts).map {
            WidgetSnapshot.Usage(provider: $0.provider, name: $0.name, remainingPercent: $0.remainingPercent,
                                 window: $0.window, resetsAt: $0.resetsAt)
        }
        return write(reload: reload) {
            if let saved = $0.machine, let expected, saved != expected { return false }
            guard $0.isReplaced(by: usage, from: machine, readAt: readAt) else { return false }
            $0.apm = numbers.apm   // nil = no server measured it in the last minute: "–"
            $0.usage = usage
            $0.machine = machine.isEmpty ? $0.machine : machine
            $0.updatedAt = readAt
            return true
        }
    }

    #if !HERDR_WIDGET_EXTENSION
    private static var lookedElsewhere = Date.distantPast

    /// The machine open in the app (`shown`, `SessionChoice.machineKey`) reports no account
    /// usage: herdr answers `accounts.list` from its own `[[accounts]]` only, never a
    /// federated machine's. Take one answer from a saved machine that reports some, the one
    /// the widget shows already first, so the widget keeps the owner's usage whichever
    /// machine the app is on. At most every two minutes, like the widget's own refresh.
    // ponytail: with no saved machine reporting usage, each look asks every one of them
    // once (over the Feed's connections). Remember which report none if that ever matters.
    static func updateUsage(notFrom shown: String) async {
        guard Date().timeIntervalSince(lookedElsewhere) >= 2 * 60 else { return }
        lookedElsewhere = Date()
        let parts = WidgetSnapshot.load()?.machine?.split(separator: "#", maxSplits: 1).map(String.init) ?? []
        let current = parts.first
        let saved: [(host: SavedHost, creds: SSHCredentials)] = SavedHostsStore.shared.hosts.compactMap { host in
            SavedHostsStore.shared.credentials(for: host).map { (host, $0) }
        }.filter { SessionChoice.machineKey($0.creds) != shown }
        let first = saved.filter { SessionChoice.machineKey($0.creds) == current }
        for (host, var creds) in first + saved.filter({ SessionChoice.machineKey($0.creds) != current }) {
            guard let base = FleetClients.shared.client(for: host) else { continue }
            // The widget's machine in the session it reads (as `WidgetRefresh` does), so its
            // answer counts as the same machine's; any other in the one this device opens.
            let isCurrent = SessionChoice.machineKey(creds) == current
            creds.session = isCurrent ? parts.dropFirst().first : SessionChoice.remembered(for: creds)
            let started = Date()
            var numbers: MachineNumbers?
            do {
                numbers = try await (base.forSession(creds.session) ?? base).machineNumbers()
            } catch TransportError.daemonUnavailable {
                // That session is not running (a machine may run named sessions only).
                guard let running = HerdrSession.anyRunning((try? await base.listSessions()) ?? []) else { continue }
                creds.session = running.default ? nil : running.name
                numbers = try? await base.forSession(creds.session)?.machineNumbers()
            } catch {
                continue
            }
            guard let numbers else { continue }
            let hasUsage = !accountUsage(accounts: numbers.accounts).isEmpty
            // The widget's own machine reporting none any more is saved too, so the widget
            // does not keep usage that is gone; the look goes on to the next machine.
            if hasUsage || isCurrent {
                update(numbers, readAt: started, machine: SessionChoice.widgetKey(creds))
            }
            if hasUsage { return }
        }
    }
    #endif

    /// The Feed's side (`WidgetSnapshot.setPending(total:byMachine:)`): the cards waiting for
    /// the owner, as the Live Activity counts them, and each machine's part of them (by
    /// `SessionChoice.machineKey`) with when it was read. The widgets reload when the count moved.
    static func update(pendingCards total: Int, byMachine: [String: (count: Int, readAt: Date)]) {
        var moved = false
        write(reload: false) {
            let before = $0.pendingCards
            $0.setPending(total: total, byMachine: byMachine)
            moved = $0.pendingCards != before
            return true
        }
        if moved { WidgetCenter.shared.reloadAllTimelines() }
    }

    /// The widget's side (`WidgetSnapshot.setPending(on:_:readAt:)`): `machine`
    /// (`SessionChoice.machineKey`) held `count` waiting cards (`feed.pending`) at `readAt`,
    /// when the request started. Dropped if that machine's count was read again since.
    static func update(pendingOn machine: String, _ count: Int, readAt: Date) {
        write(reload: false) { $0.setPending(on: machine, count, readAt: readAt) }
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

    /// Kept open once it could be opened: the roster poll writes every few seconds on the main thread, and
    /// opening a file in the app group was measured at up to 80 ms on the Mac.
    private static var lockFile: Int32 = -1

    /// `flock` on a file in the app group, shared by the app and the widget extension. Waits at most
    /// half a second (the holder only loads and saves), so neither side can hang on the other.
    // ponytail: UserDefaults reaches the other process through cfprefsd, not synchronously under
    // this lock; a file read and written under it would close that window if it ever matters.
    private static func locked<T>(_ body: () -> T) -> T? {
        if lockFile < 0, let dir = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: WidgetSnapshot.appGroup) {
            lockFile = open(dir.appendingPathComponent("widget-snapshot.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        }
        let fd = lockFile
        guard fd >= 0 else { return body() }
        for _ in 0..<20 {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                defer { flock(fd, LOCK_UN) }
                return body()
            }
            usleep(25_000)
        }
        return nil
    }
}
