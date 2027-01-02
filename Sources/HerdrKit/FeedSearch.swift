import Foundation

/// The Feed's search: a thread matches when every word of the query (split on whitespace) is
/// somewhere in its text, ignoring case, diacritics and width, so "redis 稳定" finds a card
/// with "Redis" in its title and "稳定性" in a step.
public enum FeedSearch {
    public static func words(_ query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    public static func matches(_ thread: FeedThread, messages: [FeedMessage] = [], query: String) -> Bool {
        matches(folded: folded(text(thread, messages: messages)), words: words(query).map(folded))
    }

    /// Without case, diacritics and width, so that searching it is a plain comparison of bytes.
    static func folded(_ text: String) -> String {
        var text = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .precomposedStringWithCanonicalMapping
        text.makeContiguousUTF8()
        return text
    }

    static func matches(folded text: String, words: [String]) -> Bool {
        words.allSatisfy { word in
            word.isEmpty || text.utf8.withContiguousStorageIfAvailable { text in
                var word = word
                return word.withUTF8 { memmem(text.baseAddress!, text.count, $0.baseAddress!, $0.count) != nil }
            } ?? text.contains(word)
        }
    }

    /// Everything the owner may search a thread by, one field a line.
    static func text(_ thread: FeedThread, messages: [FeedMessage]) -> String {
        var fields: [String?] = messages.map(\.text)
        for entry in thread.members {
            fields += [entry.title, entry.summary, entry.body, entry.cardID, entry.questionID, entry.source,
                       entry.asker?.agent, entry.replySummary, entry.reply?.action, entry.receipt?.text, entry.receipt?.by,
                       entry.outcome]
            if let work = entry.work { fields += [work.progress, work.next, work.blockedOn, work.agent] }
        }
        for step in thread.steps { fields += [step.text, step.by, step.kind] }
        return fields.compactMap { $0 }.joined(separator: "\n")
    }
}

/// Searches the feed off the main thread, and keeps each thread's folded text from one search to
/// the next: folding every card's words takes a few hundred milliseconds, searching them a few.
public actor FeedSearcher {
    public struct Card: Sendable {
        let thread: FeedThread, messages: [FeedMessage], version: Int
        public init(thread: FeedThread, messages: [FeedMessage], version: Int) {
            (self.thread, self.messages, self.version) = (thread, messages, version)
        }
    }
    private var texts: [String: (version: Int, text: String)] = [:]
    public init() {}

    /// The keys of the threads that match.
    public func search(_ query: String, in cards: [Card]) -> Set<String> {
        var kept: [String: (version: Int, text: String)] = [:]
        let words = FeedSearch.words(query).map(FeedSearch.folded)
        var found = Set<String>()
        for card in cards {
            let key = card.thread.key
            let text = texts[key].flatMap { $0.version == card.version ? $0.text : nil }
                ?? FeedSearch.folded(FeedSearch.text(card.thread, messages: card.messages))
            kept[key] = (card.version, text)
            if FeedSearch.matches(folded: text, words: words) { found.insert(key) }
        }
        texts = kept
        return found
    }
}
