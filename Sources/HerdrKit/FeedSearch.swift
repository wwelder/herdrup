import Foundation

/// The Feed's search: a thread matches when every word of the query (split on whitespace) is
/// somewhere in its text, ignoring case, diacritics and width, so "redis 稳定" finds a card
/// with "Redis" in its title and "稳定性" in a step.
public enum FeedSearch {
    public static func words(_ query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    public static func matches(_ thread: FeedThread, messages: [FeedMessage] = [], query: String) -> Bool {
        let words = words(query)
        guard !words.isEmpty else { return true }
        let text = self.text(thread, messages: messages)
        return words.allSatisfy { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil }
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
