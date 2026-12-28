import Foundation

/// What of an agent's Markdown reply is worth reading aloud (Gram's speaker): the prose the
/// chat shows (`ChatMarkdown.blocks`), without code, diagrams, tables, link targets or
/// Markdown marks, cut at a sentence end.
public enum SpeakableText {
    /// About two minutes of speech.
    public static let limit = 1200

    public static func from(_ markdown: String, limit: Int = limit) -> String {
        var lines: [String] = []
        for block in ChatMarkdown.blocks(markdown) {
            switch block {
            case .paragraph(let text), .heading(_, let text), .quote(let text):
                lines.append(text)
            case .list(_, _, let items):
                lines += items.map(\.text)
            case .code, .diagram, .table, .rule:
                continue
            }
        }
        let text = lines.map(plain).filter { !$0.isEmpty }.joined(separator: "\n")
        guard text.count > limit else { return text }
        let head = text.prefix(limit)
        // The last sentence end in the second half, else the cut as it falls.
        if let end = head.lastIndex(where: { ".!?。！？\n".contains($0) }),
           head.distance(from: head.startIndex, to: end) > limit / 2 {
            return String(head[...end]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return String(head) + "…"
    }

    /// A block's inline Markdown as plain words.
    private static func plain(_ text: String) -> String {
        var text = text.replacingOccurrences(of: #"!?\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
        for link in WebLink.matches(in: text).reversed() { text.removeSubrange(link.range) }
        return text
            .replacingOccurrences(of: #"[*_`~]+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}
