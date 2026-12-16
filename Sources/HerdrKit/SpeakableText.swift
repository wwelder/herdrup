import Foundation

/// What of an agent's Markdown reply is worth reading aloud (Gram's speaker): the prose,
/// without code blocks, tables, link targets or Markdown marks, cut at a sentence end.
public enum SpeakableText {
    /// About two minutes of speech.
    public static let limit = 1200

    public static func from(_ markdown: String, limit: Int = limit) -> String {
        var lines: [String] = []
        var inCode = false
        for raw in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") { inCode.toggle(); continue }
            if inCode || line.hasPrefix("|") { continue }
            line = line.replacingOccurrences(of: #"^(#{1,6}|>+|[-*+]|\d+[.)])\s+"#, with: "", options: .regularExpression)
            line = line.replacingOccurrences(of: #"!?\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
            line = line.replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
            line = line.replacingOccurrences(of: #"[*_`~]+"#, with: "", options: .regularExpression)
            if !line.isEmpty { lines.append(line) }
        }
        let text = lines.joined(separator: "\n")
            .replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
        guard text.count > limit else { return text }
        let head = text.prefix(limit)
        // The last sentence end in the second half, else the cut as it falls.
        if let end = head.lastIndex(where: { ".!?。！？\n".contains($0) }),
           head.distance(from: head.startIndex, to: end) > limit / 2 {
            return String(head[...end]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return String(head) + "…"
    }
}
