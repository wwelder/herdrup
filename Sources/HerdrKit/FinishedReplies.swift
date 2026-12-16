/// Gram's speaker's reading of an agent's transcript: which turns ended, with their final
/// answers. herdr's `after` cursor says what is new, so the machine decides, never the phone's
/// clock, and every turn that ends while the speaker follows is read once, however many ended
/// while the phone was away. An aborted or failed turn, or one without a final answer, is not
/// read.
///
/// Where reading starts after a restart is the last turn end seen: a restart in the same
/// conversation reads only what follows it (and nothing when the history no longer holds it),
/// another conversation in the pane is read from its start. The speaker's first contact reads
/// nothing, unless the agent had no transcript yet.
public struct FinishedReplies: Sendable {
    /// herdr's cursor: the next `after` fetch. Nil until a stretch of history was taken.
    public private(set) var after: String?
    private var session: String?
    /// What was seen of each conversation the speaker followed, kept while it listens, so a
    /// pane that goes back to an earlier conversation reads on from where it was.
    private struct Progress: Sendable {
        /// The last turn end seen: where a restart reads from.
        var anchor: String?
        var ended = Set<String>()
        var spoken = Set<String>()
    }
    private var progress: [String: Progress] = [:]
    private var current = Progress()
    /// The replies of the latest turn, in order, by id: herdr re-sends one when it changes
    /// (a reply becoming final as a trailing tool ends), which may come with a later turn end.
    private var turn: [(id: String, text: String, final: Bool)] = []

    public init() {}

    private var firstContact: Bool { session == nil && progress.isEmpty }

    private func known(_ id: String?) -> Progress? {
        id == session && !firstContact ? current : progress[id ?? ""]
    }

    /// Whether a stretch of history (newest page first, then older ones before it) must reach
    /// further back before `start` can tell what in it is new: a conversation not followed
    /// before (or a fresh agent's), back to its start; a known one, back to its last turn end
    /// seen.
    public func needsOlder(_ entries: [TranscriptEntry], session id: String?, freshAgent: Bool = false) -> Bool {
        if firstContact { return freshAgent }
        guard let seen = known(id) else { return true }
        guard let anchor = seen.anchor else { return false }
        return !entries.contains { $0.id == anchor }
    }

    /// Takes a stretch of history, oldest first, and returns the answers to read. `freshAgent`:
    /// the speaker began before the agent had a transcript, so on first contact all of it is new.
    public mutating func start(_ entries: [TranscriptEntry], session id: String?, after cursor: String?,
                               freshAgent: Bool = false) -> [String] {
        let first = firstContact
        let seen = first ? nil : known(id)
        if let session, !first { progress[session] = current }
        current = seen ?? Progress()
        session = id
        after = cursor
        turn = []
        // A known conversation reads what follows its last turn end seen, compared with the
        // anchor as it was before this stretch; when the stretch does not hold it, history was
        // rewound (or reaches past what was fetched) and none of it is read.
        let previous = seen?.anchor
        let found = previous.map { anchor in entries.contains { $0.id == anchor } } ?? false
        var live = first ? freshAgent : seen == nil
        var answers: [String] = []
        for entry in entries {
            if let answer = take(entry, resent: false, speaking: live) { answers.append(answer) }
            if found, !live, entry.id == previous { live = true }
        }
        return answers
    }

    /// The final answers of the turns that ended in `page`, an `after` page, oldest first; nil
    /// when the page is of another conversation, which starts again from its newest page.
    public mutating func next(_ page: AgentTranscriptPage) -> [String]? {
        if let id = page.sessionID, let session, id != session { return nil }
        if let cursor = page.after { after = cursor }
        let resent = Set(page.resent ?? [])
        return page.entries.compactMap { take($0, resent: resent.contains($0.id), speaking: true) }
    }

    /// One entry, in order. A re-sent entry only updates a reply of the latest turn.
    private mutating func take(_ entry: TranscriptEntry, resent: Bool, speaking: Bool) -> String? {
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
            current.anchor = entry.id   // the latest turn end in the history as it now is
            guard current.ended.insert(entry.id).inserted else { return nil }
            guard let reply = turn.last(where: \.final) else { return nil }
            // Spoken once, even when a later turn end of the same turn finds it again.
            guard current.spoken.insert(reply.id).inserted, status == .done, speaking else { return nil }
            return reply.text
        default:
            break
        }
        return nil
    }
}
