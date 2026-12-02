import Foundation
import HerdrKit

/// The widget's own refresh, so its numbers move while the app is closed: one `accounts.list`
/// over SSH to the machine the app last showed (usage and APM in one answer), the way the share
/// extension reaches it. iOS decides when a timeline reloads (roughly every 15-30 min for a
/// widget on screen); this runs at each reload.
///
/// The machine's key is readable only while the phone is unlocked (Keychain
/// `WhenUnlockedThisDeviceOnly`), so a reload on a locked phone keeps the last numbers; the
/// "updated" time on the widget says how old they are.
enum WidgetRefresh {
    /// Numbers this fresh are not fetched again: the app is open and polling, or a reload just ran.
    static let minimumAge: TimeInterval = 2 * 60
    /// The whole fetch, SSH setup included; WidgetKit allows a timeline request about 30 s.
    static let deadline: UInt64 = 20_000_000_000

    /// The snapshot to draw: fresh from the machine when it can be had in time, else the last one.
    static func snapshot() async -> WidgetSnapshot? {
        let saved = WidgetSnapshot.load()
        if let saved, Date().timeIntervalSince(saved.updatedAt) < minimumAge { return saved }
        // A snapshot from before `machine` was recorded may use the only saved machine; one
        // naming a machine that is gone gets no substitute.
        let target = saved?.machine == nil ? onlyMachine() : credentials(for: saved?.machine ?? "")
        guard let target else { return saved }
        let key = SessionChoice.widgetKey(target)
        let started = Date()
        let transport = CitadelTransport(credentials: target, hostKeyPolicy: KeychainHostKeyPolicy.shared)
        let numbers = await firstOf(
            { try? await HerdrClient(transport: transport).machineNumbers() },
            orNilAfter: deadline)
        // Closing also unblocks a request still stuck in SSH setup after the deadline.
        await transport.close()
        guard let numbers else { return saved }
        // The app may have moved to another machine, or saved newer numbers, while this was out.
        // ponytail: check-then-write across processes; the app re-saves on its next poll anyway.
        let current = WidgetSnapshot.load()
        guard current?.machine ?? key == key, (current?.updatedAt ?? .distantPast) < started else { return current }
        await WidgetSync.update(numbers, readAt: Date(), machine: key, reload: false)
        return WidgetSnapshot.load()
    }

    /// The saved machine behind a `user@host:port#session` key, with its secret.
    private static func credentials(for key: String) -> SSHCredentials? {
        let parts = key.split(separator: "#", maxSplits: 1).map(String.init)
        SavedHostsStore.shared.reload()
        for host in SavedHostsStore.shared.hosts {
            guard var creds = credentials(host), SessionChoice.machineKey(creds) == parts[0] else { continue }
            creds.session = parts.count > 1 ? parts[1] : nil
            return creds
        }
        return nil
    }

    private static func onlyMachine() -> SSHCredentials? {
        SavedHostsStore.shared.reload()
        let hosts = SavedHostsStore.shared.hosts
        guard hosts.count == 1, var creds = credentials(hosts[0]) else { return nil }
        creds.session = SessionChoice.remembered(for: creds)
        return creds
    }

    private static func credentials(_ host: SavedHost) -> SSHCredentials? {
        guard let endpoint = HostEndpoint.parse(host.host),
              let secret = SavedHostsStore.shared.secret(for: host), !secret.isEmpty else { return nil }
        switch host.auth {
        case .key:
            return SSHCredentials(host: endpoint.host, port: endpoint.port, username: host.username,
                                  privateKeyPEM: secret, remoteSocketPath: "")
        case .password:
            return SSHCredentials(host: endpoint.host, port: endpoint.port, username: host.username,
                                  password: secret, remoteSocketPath: "")
        }
    }

    /// `work`'s result, or nil once `nanoseconds` pass, whichever comes first. Returns at the
    /// deadline even if `work` ignores cancellation (a task group would wait for it).
    private static func firstOf<T: Sendable>(_ work: @escaping @Sendable () async -> T?,
                                             orNilAfter nanoseconds: UInt64) async -> T? {
        let once = Once()
        return await withCheckedContinuation { continuation in
            let job = Task {
                let value = await work()
                if once.claim() { continuation.resume(returning: value) }
            }
            Task {
                try? await Task.sleep(nanoseconds: nanoseconds)
                if once.claim() {
                    job.cancel()
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }
}
