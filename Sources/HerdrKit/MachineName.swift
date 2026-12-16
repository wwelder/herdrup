/// Which saved machine a name in `gram-tabs.json` means.
public enum MachineName {
    /// The index of the one machine in `machines` (label and host, as saved) whose label, host
    /// or host without its port is exactly `name` (case aside); nil when none or several are.
    /// Nothing looser: a near match could send the reader's words to another machine's agent,
    /// so a Tailscale name saved in full is matched by that full name only.
    public static func pick(_ name: String, among machines: [(label: String, host: String)]) -> Int? {
        let name = name.trimmingCharacters(in: .whitespaces).lowercased()
        let found = machines.indices.filter { index in
            let (label, host) = machines[index]
            return [label, host, HostEndpoint.parse(host)?.host ?? host].contains { $0.lowercased() == name }
        }
        return found.count == 1 ? found[0] : nil
    }
}
