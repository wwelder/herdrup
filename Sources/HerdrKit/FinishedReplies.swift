/// Gram's speaker's reading of an agent's transcript: which turns ended, with their final
/// answers. Every turn that ends after listening began is read once, however many ended while
/// the phone was away, after a lost cursor, a failed fetch or a rewind. An aborted or failed
/// turn, or one without a final answer, is not read.
///
/// The machine decides what is new, never the phone's clock or snapshots of the history:
/// - **Where listening began** is dated on the machine's clock: herdr's clock at the first
///   page read (`now_unix_ms`) minus the time the phone measured since it began listening.
/// - **In a conversation**, herdr numbers the turn ends (`seq`): once one is known, a higher
///   one is new. A conversation first met (the one shown at the start, a new one, or an old one
///   resumed in the pane) is new after its last turn end that ended before listening began.
/// - **An older herdr** numbers nothing: only what its `after` pages bring is read, and a
///   restart reads none of what ended meanwhile.
public struct FinishedReplies: Sendable {
    /// herdr's cursor: the next `after` fetch. Nil until a stretch of history was taken.
    public private(set) var after: String?
    private var session: String?
    /// Where listening began, in machine time (unix ms); nil before the first page read.
    private var since: UInt64?
    /// Per conversation, the `seq` of the newest turn end passed: a higher one is new.
    private var taken: [String: UInt64] = [:]
    /// Final answers passed (read or not) and unnumbered turn ends seen, by conversation and id.
    private var passed = Set<String>()
    private var ended = Set<String>()
    /// The replies of the latest turn, in order, by id: herdr re-sends one when it changes
    /// (a reply becoming final as a trailing tool ends), which may come with a later turn end.
    private var turn: [(id: String, text: String, final: Bool)] = []

    public init() {}

    /// The first page read dates where listening began: herdr's clock then, minus
    /// `listenedMs`, the time the phone has listened (a duration, so no shared clock). Later
    /// pages change nothing. An older herdr without a clock: its newest entry stands in.
    public mutating func meet(_ page: AgentTranscriptPage, listenedMs: UInt64) {
        guard since == nil else { return }
        if let now = page.nowUnixMs, now > 0 {
            since = now > listenedMs ? now - listenedMs : 0
        } else {
            since = page.entries.map(\.tsMs).max() ?? 0
        }
    }

    /// Whether a stretch of history (newest page first, then older ones before it) must reach
    /// further back before `start` can tell what in it is new: back to a turn end already
    /// passed, or (a conversation first met) one that ended before listening began; else to
    /// the conversation's start.
    public func needsOlder(_ entries: [TranscriptEntry], session id: String?) -> Bool {
        let ends = entries.filter(\.isTurnEnd)
        if ends.contains(where: { $0.seq == 0 }) { return false }   // unnumbered: nothing to find
        if let last = taken[id ?? ""] { return !ends.contains { $0.seq <= last } }
        guard let since else { return true }
        return !ends.contains { $0.tsMs > 0 && $0.tsMs <= since }
    }

    /// Takes a stretch of history, oldest first, and returns the answers to read.
    public mutating func start(_ entries: [TranscriptEntry], session id: String?, after cursor: String?) -> [String] {
        let key = id ?? ""
        if taken[key] == nil {
            // Met for the first time: what ended before listening began (or at an unknown time) is
            // not new. Only numbered turn ends set this; otherwise a later one decides by its time.
            let numbered = entries.filter { $0.isTurnEnd && $0.seq > 0 }
            if !numbered.isEmpty {
                taken[key] = numbered.filter { $0.tsMs <= since ?? 0 }.map(\.seq).max() ?? 0
            }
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
            let new: Bool
            if entry.seq > 0 {
                if let last = taken[key] {
                    new = entry.seq > last
                } else {
                    new = entry.tsMs > (since ?? .max)
                }
                taken[key] = max(taken[key] ?? 0, entry.seq)
            } else {
                new = ended.insert("\(key)/\(entry.id)").inserted && live
            }
            // A final answer is passed at the first turn end that finds it, read or not, so a
            // later turn end of the same turn never brings it back.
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
