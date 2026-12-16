/// Which saved machine a name in `gram-tabs.json` means.
public enum MachineName {
    /// The index of the one machine in `machines` (label and host, as saved) that `name`
    /// means; nil when none or several do. By name first: the label, the host, the host
    /// without its port, or a host name's first part (`penthouse` for
    /// `penthouse.tail1234.ts.net`). Else by address: a machine saved by an address that is one
    /// of `addresses`, what `name` resolves to on this device.
    public static func pick(_ name: String, among machines: [(label: String, host: String)],
                            addresses: [String] = []) -> Int? {
        let name = name.trimmingCharacters(in: .whitespaces).lowercased()
        let byName = machines.indices.filter { names(of: machines[$0].label, machines[$0].host).contains(name) }
        if !byName.isEmpty { return byName.count == 1 ? byName[0] : nil }
        let wanted = Set(addresses.map { $0.lowercased() })
        let byAddress = machines.indices.filter { wanted.contains(bare(machines[$0].host)) }
        return byAddress.count == 1 ? byAddress[0] : nil
    }

    private static func bare(_ host: String) -> String {
        (HostEndpoint.parse(host)?.host ?? host).lowercased()
    }

    private static func names(of label: String, _ host: String) -> [String] {
        let bare = bare(host)
        var names = [label.lowercased(), host.lowercased(), bare]
        let isAddress = bare.contains(":") || bare.allSatisfy { $0.isNumber || $0 == "." }
        if !isAddress, let first = bare.split(separator: ".").first {
            names.append(String(first))
        }
        return names
    }
}
