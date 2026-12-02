import Foundation
import HerdrKit

/// The widget's own refresh, so its numbers move while the app is closed: one `accounts.list`
/// over SSH to the machine the app last showed (usage, APM and cards in one answer), the way the
/// share extension reaches it. iOS decides when a timeline reloads (roughly every 15-30 min for
/// a widget on screen); this runs at each reload.
///
/// The machine's key is readable only while the phone is unlocked (Keychain
/// `WhenUnlockedThisDeviceOnly`), so a reload on a locked phone keeps the last numbers; the
/// "updated" time on the widget says how old they are.
enum WidgetRefresh {
    /// Numbers this fresh are not fetched again: the app is open and polling, or a reload just ran.
    static let minimumAge: TimeInterval = 2 * 60

    /// The snapshot to draw: fresh from the machine when it can be had in time, else the last one.
    static func snapshot() async -> WidgetSnapshot? {
        let saved = WidgetSnapshot.load()
        if let saved, Date().timeIntervalSince(saved.updatedAt) < minimumAge { return saved }
        guard let target = saved?.hostKey.flatMap(machine(for:)) ?? onlyMachine() else { return saved }
        let transport = CitadelTransport(credentials: target, hostKeyPolicy: KeychainHostKeyPolicy.shared)
        // ponytail: 20 s cap, well inside what WidgetKit allows a timeline request; a sleeping
        // machine just leaves the last numbers.
        let numbers = try? await withDeadline(seconds: 20) {
            try await HerdrClient(transport: transport).machineNumbers()
        }
        await transport.close()
        guard let numbers else { return saved }
        await WidgetSync.update(numbers, hostKey: saved?.hostKey ?? SessionChoice.storeKey(target), reload: false)
        return WidgetSnapshot.load()
    }

    /// The saved machine behind a home's `host:port#session` key, with its secret.
    private static func machine(for hostKey: String) -> SSHCredentials? {
        let parts = hostKey.split(separator: "#", maxSplits: 1).map(String.init)
        SavedHostsStore.shared.reload()
        for host in SavedHostsStore.shared.hosts {
            guard var creds = credentials(host), HostKey.canonical(host: creds.host, port: creds.port) == parts[0]
            else { continue }
            creds.session = parts.count > 1 ? parts[1] : nil
            return creds
        }
        return nil
    }

    /// A snapshot from before `hostKey` existed: ask the one saved machine, if there is only one.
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

    private struct TimedOut: Error {}

    private static func withDeadline<T: Sendable>(seconds: Double, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw TimedOut()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw TimedOut() }
            return first
        }
    }
}
