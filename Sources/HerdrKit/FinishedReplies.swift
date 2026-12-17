/// Gram's speaker's reading of an agent's transcript: which turns ended, with their final
/// answers. Every turn that ends after listening began is read once, however many ended while
/// the phone was away, after a lost cursor, a failed fetch or a rewind. An aborted or failed
/// turn, or one without a final answer, is not read.
///
/// The machine decides what is new, never the phone's clock or snapshots of the history:
/// - **Where listening began** is dated on the machine's clock: herdr's clock on a page
///   (`now_unix_ms`) minus how long the phone had listened when it asked for that page. herdr
///   reads its clock after the request left, so this is never before listening began; it can be
///   later by the request's way there.
/// - **A conversation first met** (the one shown at the start, a new one, an old one resumed in
///   the pane): each turn end in it is new if it ended after listening began; one of unknown
///   time is not. After that, herdr's numbering (`seq`) says: a higher one than the newest
///   passed is new.
/// - **Each turn end is handled once**, by id: seeing it again in a later snapshot changes
///   nothing. A final answer is passed at the first turn end that finds it, read or not.
/// - **An older herdr** (no clock, no `seq`) is followed live: what its `after` pages bring.
public struct FinishedReplies: Sendable {
    /// herdr's cursor: the next `after` fetch. Nil until a stretch of history was taken.
    public private(set) var after: String?
    private var session: String?
    /// Where listening began, in machine time (unix ms); nil before the first page read.
    private var since: UInt64?
    /// `since` comes from herdr's clock. Without one (an older herdr) nothing older is fetched.
    private var clocked = false
    /// Per conversation, the `seq` of the newest turn end passed: a higher one is new.
    private var taken: [String: UInt64] = [:]
    /// `start` is reading a conversation met for the first time: every turn end in that stretch
    /// is judged by when it ended.
    private var meeting = false
    /// Turn ends handled and final answers passed (read or not), by conversation and id.
    private var ended = Set<String>()
    private var passed = Set<String>()
    /// The replies of the latest turn, in order, by id: herdr re-sends one when it changes
    /// (a reply becoming final as a trailing tool ends), which may come with a later turn end.
    private var turn: [(id: String, text: String, final: Bool)] = []

    public init() {}

    /// A page read dates where listening began: herdr's clock on it minus `listenedMs`, how long
    /// the phone had listened when it sent the request. Only the first page with a clock counts;
    /// before one (an older herdr) the newest entry stands in and nothing older is fetched.
    public mutating func meet(_ page: AgentTranscriptPage, listenedMs: UInt64) {
        if let now = page.nowUnixMs, now > 0 {
            guard !clocked else { return }
            since = now > listenedMs ? now - listenedMs : 0
            clocked = true
        } else if since == nil {
            since = page.entries.map(\.tsMs).max() ?? 0
        }
    }

    /// Whether a stretch of history (newest page first, then older ones before it) must reach
    /// further back before `start` can tell what in it is new: back to a turn end already
    /// passed or, in a conversation first met, one that ended before listening began; else to
    /// the conversation's start.
    public func needsOlder(_ entries: [TranscriptEntry], session id: String?) -> Bool {
        guard clocked, let since else { return false }
        let ends = entries.filter(\.isTurnEnd)
        if ends.contains(where: { $0.seq == 0 }) { return false }
        if let last = taken[id ?? ""] { return !ends.contains { $0.seq <= last } }
        return !ends.contains { $0.tsMs > 0 && $0.tsMs <= since }
    }

    /// Takes a stretch of history, oldest first, and returns the answers to read.
    public mutating func start(_ entries: [TranscriptEntry], session id: String?, after cursor: String?) -> [String] {
        session = id
        after = cursor
        turn = []
        meeting = taken[id ?? ""] == nil
        defer { meeting = false }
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
            guard ended.insert("\(key)/\(entry.id)").inserted else { return nil }
            let new: Bool
            if entry.seq == 0 {
                new = live   // an older herdr: only what its after pages bring
            } else if !meeting, let last = taken[key] {
                new = entry.seq > last
            } else {
                // A conversation first met: by when the turn ended; an unknown time is not new.
                new = clocked && entry.tsMs > 0 && entry.tsMs > since ?? .max
            }
            if entry.seq > 0 { taken[key] = max(taken[key] ?? 0, entry.seq) }
            guard let reply = turn.last(where: \.final),
                  passed.insert("\(key)/\(reply.id)").inserted else { return nil }
            return new && status == .done ? reply.text : nil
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
