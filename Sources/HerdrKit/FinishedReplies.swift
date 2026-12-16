/// Gram's speaker's reading of an agent's transcript: which turns ended, with their final
/// answers. herdr's `after` cursor says what is new, so the machine decides, never the phone's
/// clock, and every turn that ends while the speaker follows is read once, however many ended
/// while the phone was away. An aborted or failed turn, or one without a final answer, is not
/// read; nor is an entry herdr re-sent from before the cursor.
public struct FinishedReplies: Sendable {
    /// herdr's cursor: the next `after` fetch.
    public private(set) var after: String?
    private var session: String?
    /// The final answer of the turn under way, which may end on a later page.
    private var answer: String?
    private var read = Set<String>()

    public init() {}

    /// Starts from `page`, a newest page. Its finished turns are read only with `readingAll`:
    /// a conversation that began while the speaker followed, or an agent that had no transcript
    /// when it began. A turn already read is never read again.
    public mutating func start(_ page: AgentTranscriptPage, readingAll: Bool) -> [String] {
        after = page.after
        session = page.sessionID
        answer = nil
        let answers = take(page.entries, resent: [])
        return readingAll ? answers : []
    }

    /// The final answers of the turns that ended in `page`, an `after` page, oldest first; nil
    /// when the page is of another conversation, which starts again from its newest page.
    public mutating func next(_ page: AgentTranscriptPage) -> [String]? {
        if let id = page.sessionID, let session, id != session { return nil }
        if let cursor = page.after { after = cursor }
        return take(page.entries, resent: Set(page.resent ?? []))
    }

    private mutating func take(_ entries: [TranscriptEntry], resent: Set<String>) -> [String] {
        var answers: [String] = []
        for entry in entries where !resent.contains(entry.id) {
            switch entry.kind {
            case .user:
                answer = nil
            case .reply(let text, true):
                answer = text
            case .turnEnd(let status, _):
                if read.insert(entry.id).inserted, status == .done, let answer { answers.append(answer) }
                answer = nil
            default:
                continue
            }
        }
        return answers
    }
}
