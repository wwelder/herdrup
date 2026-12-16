/// Which final answers in an agent's transcript are new, for Gram's speaker: each one once,
/// in order, when its turn ends. Fed the entries `agent.transcript` returns with an `after`
/// cursor, which repeats an entry that changed (a reply still being written).
public struct FinishedReplies: Sendable {
    private var seen: Set<String>
    private var pending: [(id: String, text: String)] = []

    /// `baseline` is what the conversation held when listening began: none of it is new.
    public init(baseline: [TranscriptEntry]) {
        seen = Set(baseline.map(\.id))
    }

    /// The final answers of the turns that ended in `entries`.
    public mutating func take(_ entries: [TranscriptEntry]) -> [String] {
        var finished: [String] = []
        for entry in entries where !seen.contains(entry.id) {
            switch entry.kind {
            case .reply(let text, true):
                if let index = pending.firstIndex(where: { $0.id == entry.id }) {
                    pending[index].text = text
                } else {
                    pending.append((entry.id, text))
                }
            case .turnEnd:
                seen.insert(entry.id)
                seen.formUnion(pending.map(\.id))
                finished += pending.map(\.text)
                pending = []
            default:
                continue
            }
        }
        return finished
    }
}
