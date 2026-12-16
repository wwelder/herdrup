/// The finished turns in a page of an agent's transcript, for Gram's speaker: each turn that
/// ended `done` at or after `since` and is not in `read`, with its final answer. Read from a
/// page fetched after the turn ended, so the answer is whole; an aborted or failed turn, or
/// one without a final answer, is not read.
public enum FinishedReplies {
    // ponytail: `since` is the phone's clock against the machine's `ts_ms`; a turn that ends
    // within the clocks' skew of the speaker being switched on may be read or not.
    public static func turns(in entries: [TranscriptEntry], since: UInt64, excluding read: Set<String>)
        -> [(turnEnd: String, answer: String)] {
        var answer: String?
        var turns: [(turnEnd: String, answer: String)] = []
        for entry in entries {
            switch entry.kind {
            case .user:
                answer = nil
            case .reply(let text, true):
                answer = text
            case .turnEnd(let status, _):
                if status == .done, entry.tsMs >= since, !read.contains(entry.id), let answer {
                    turns.append((entry.id, answer))
                }
                answer = nil
            default:
                continue
            }
        }
        return turns
    }
}
