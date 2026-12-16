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
    /// The last turn end seen: where a restart in the same conversation reads from.
    private var anchor: String?
    /// The turn ends seen in this conversation, and the replies already spoken.
    private var ended = Set<String>()
    private var spoken = Set<String>()
    /// The replies of the latest turn, in order, by id: herdr re-sends one when it changes
    /// (a reply becoming final as a trailing tool ends), which may come with a later turn end.
    private var turn: [(id: String, text: String, final: Bool)] = []

    public init() {}

    /// Whether a stretch of history (newest page first, then older ones before it) must reach
    /// further back before `start` can tell what in it is new: for another conversation, back to
    /// its start; for the same one, back to the last turn end seen.
    public func needsOlder(_ entries: [TranscriptEntry], session id: String?) -> Bool {
        guard session != nil else { return false }   // first contact: nothing in it is read
        if id != session { return true }
        guard let anchor else { return false }
        return !entries.contains { $0.id == anchor }
    }

    /// Takes a stretch of history, oldest first, `complete` when it reaches the conversation's
    /// start, and returns the answers to read. `freshAgent`: the speaker began before the agent
    /// had a transcript, so on first contact all of it is new.
    public mutating func start(_ entries: [TranscriptEntry], session id: String?, after cursor: String?,
                               freshAgent: Bool = false) -> [String] {
        let firstContact = session == nil
        let sameConversation = !firstContact && id == session
        let found = sameConversation && anchor.map { anchor in entries.contains { $0.id == anchor } } == true
        if !sameConversation {
            ended = []
            spoken = []
            turn = []
        }
        session = id
        after = cursor
        // Before the anchor (same conversation) everything was seen; when it is gone, history
        // was rewound or reaches past what was fetched, and none of it is read.
        var live = firstContact ? freshAgent : !sameConversation
        var answers: [String] = []
        for entry in entries {
            if let answer = take(entry, resent: false, speaking: live) { answers.append(answer) }
            if found, !live, entry.id == anchor { live = true }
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
            guard ended.insert(entry.id).inserted else { return nil }
            anchor = entry.id
            guard let reply = turn.last(where: \.final) else { return nil }
            // Spoken once, even when a later turn end of the same turn finds it again.
            guard spoken.insert(reply.id).inserted, status == .done, speaking else { return nil }
            return reply.text
        default:
            break
        }
        return nil
    }
}
