/// Gram's speaker's reading of an agent's transcript: which turns ended, with their final
/// answers. The machine numbers each conversation's turn ends (herdr's `seq`), so what is new
/// is a turn end numbered after the last one taken in that conversation, never a guess from
/// the phone's clock or from snapshots of the history: every turn that ends while the speaker
/// listens is read once, however many ended while the phone was away, after a lost cursor, a
/// failed fetch or a rewind. An aborted or failed turn, or one without a final answer, is not
/// read.
///
/// Listening begins at the first contact: the conversation shown then is new after its newest
/// turn end. A conversation met later reads the turns that ended after the newest entry seen at
/// that contact (machine time), so a new one is read from its start and an old one resumed in
/// the pane is not read again. An agent with no transcript at the start is new from its start.
public struct FinishedReplies: Sendable {
    /// herdr's cursor: the next `after` fetch. Nil until a stretch of history was taken.
    public private(set) var after: String?
    private var session: String?
    /// The machine time of the newest entry at the first contact; nil before it.
    private var since: UInt64?
    /// Per conversation, the `seq` of the last turn end taken: a higher one is new.
    private var taken: [String: UInt64] = [:]
    /// Replies read and turn ends seen, by conversation and id.
    private var spoken = Set<String>()
    private var ended = Set<String>()
    /// The replies of the latest turn, in order, by id: herdr re-sends one when it changes
    /// (a reply becoming final as a trailing tool ends), which may come with a later turn end.
    private var turn: [(id: String, text: String, final: Bool)] = []

    public init() {}

    /// Whether a stretch of history (newest page first, then older ones before it) must reach
    /// further back before `start` can tell what in it is new: back to a turn end that is not new
    /// (the newest one, at the first contact), or to the conversation's start.
    public func needsOlder(_ entries: [TranscriptEntry], session id: String?, freshAgent: Bool = false) -> Bool {
        let ends = entries.filter(\.isTurnEnd)
        // An older herdr does not number turn ends: nothing older can tell more.
        if ends.contains(where: { $0.seq == 0 }) { return false }
        guard let since else { return freshAgent || ends.isEmpty }
        if let last = taken[id ?? ""] { return !ends.contains { $0.seq <= last } }
        return !ends.contains { $0.tsMs <= since }
    }

    /// Takes a stretch of history, oldest first, and returns the answers to read. `freshAgent`:
    /// the speaker began before the agent had a transcript, so on first contact all of it is new.
    public mutating func start(_ entries: [TranscriptEntry], session id: String?, after cursor: String?,
                               freshAgent: Bool = false) -> [String] {
        let key = id ?? ""
        let ends = entries.filter(\.isTurnEnd)
        if since == nil {
            since = freshAgent ? 0 : entries.map(\.tsMs).max() ?? 0
            taken[key] = freshAgent ? 0 : ends.map(\.seq).max() ?? 0
        } else if taken[key] == nil, let since {
            taken[key] = ends.filter { $0.tsMs <= since }.map(\.seq).max() ?? 0
        }
        session = id
        after = cursor
        turn = []
        return entries.compactMap { take($0, resent: false, live: false) }
    }

    /// The final answers of the turns that ended in `page`, an `after` page, oldest first; nil
    /// when the page is of another conversation, which starts again from its newest page.
    public mutating func next(_ page: AgentTranscriptPage) -> [String]? {
        if let id = page.sessionID, let session, id != session { return nil }
        if let cursor = page.after { after = cursor }
        let resent = Set(page.resent ?? [])
        return page.entries.compactMap { take($0, resent: resent.contains($0.id), live: true) }
    }

    /// One entry, in order. A re-sent entry only updates a reply of the latest turn.
    private mutating func take(_ entry: TranscriptEntry, resent: Bool, live: Bool) -> String? {
        let key = session ?? ""
        switch entry.kind {
        case .user where !resent:
            turn = []
        case .reply(let text, let final):
            if let index = turn.firstIndex(where: { $0.id == entry.id }) {
                turn[index] = (entry.id, text, final)
            } else if !resent {
                turn.append((entry.id, text, final))
            }
        case .turnEnd(let status, _) where !resent:
            if entry.seq > 0 {
                guard entry.seq > taken[key, default: 0] else { return nil }
                taken[key] = entry.seq
            } else {
                // ponytail: an older herdr numbers nothing: only what its `after` pages bring is
                // new, and a restart reads none of what ended meanwhile. Gone once herdr has seq.
                guard ended.insert("\(key)/\(entry.id)").inserted, live else { return nil }
            }
            guard status == .done, let reply = turn.last(where: \.final) else { return nil }
            // Read once, even when a later turn end of the same turn finds it again.
            guard spoken.insert("\(key)/\(reply.id)").inserted else { return nil }
            return reply.text
        default:
            break
        }
        return nil
    }
}

private extension TranscriptEntry {
    var isTurnEnd: Bool {
        if case .turnEnd = kind { return true }
        return false
    }
}
