/// Which saved machine a name in `gram-tabs.json` means.
public enum MachineName {
    /// The index of the one machine in `machines` (label and host, as saved) that `name`
    /// means; nil when none or several do. First by its label, its host or the host without
    /// its port; only when none is, by a host name's first part (`penthouse` for
    /// `penthouse.tail1234.ts.net`, a Tailscale name saved in full).
    public static func pick(_ name: String, among machines: [(label: String, host: String)]) -> Int? {
        let name = name.trimmingCharacters(in: .whitespaces).lowercased()
        for tier in [exactNames, firstPart] {
            let found = machines.indices.filter { tier(machines[$0].label, machines[$0].host).contains(name) }
            if !found.isEmpty { return found.count == 1 ? found[0] : nil }
        }
        return nil
    }

    private static func bare(_ host: String) -> String {
        (HostEndpoint.parse(host)?.host ?? host).lowercased()
    }

    private static func exactNames(_ label: String, _ host: String) -> [String] {
        [label.lowercased(), host.lowercased(), bare(host)]
    }

    private static func firstPart(_ label: String, _ host: String) -> [String] {
        let bare = bare(host)
        let isAddress = bare.contains(":") || bare.allSatisfy { $0.isNumber || $0 == "." }
        guard !isAddress, bare.contains("."), let first = bare.split(separator: ".").first else { return [] }
        return [String(first)]
    }
}
