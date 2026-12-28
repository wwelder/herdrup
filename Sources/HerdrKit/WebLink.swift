import Foundation

/// Finds the web links in running text. One rule for every surface, because the system's own
/// (`NSDataDetector`, and the Markdown parser's autolink) end a link only at white space: in
/// Chinese text, where none follows a link, they take the rest of the sentence with it.
///
/// A link is `http://`, `https://` or `www.` and the ASCII characters RFC 3986 allows. It ends
/// before anything else (CJK, full-width punctuation, quotes), before a closing bracket it did
/// not open, and before the punctuation of the sentence around it.
/// ponytail: a raw non-ASCII path (`/wiki/中文`) is cut there; a percent-encoded one is whole.
public enum WebLink {
    public struct Match: Equatable {
        public let range: Range<String.Index>
        public let url: URL
    }

    private static let pattern =
        #"(?i)(?:(?<![a-z0-9])https?://(?=[a-z0-9\[])|(?<![a-z0-9._/@-])www\.(?=[a-z0-9]))[a-z0-9\-._~:/?#\[\]@!$&'()*+,;=%]+"#

    public static func matches(in text: String) -> [Match] {
        var found: [Match] = []
        var from = text.startIndex
        while let candidate = text.range(of: pattern, options: .regularExpression, range: from..<text.endIndex) {
            let link = trimmed(text[candidate])
            if let url = url(link) { found.append(Match(range: link.startIndex..<link.endIndex, url: url)) }
            from = link.isEmpty ? candidate.upperBound : link.endIndex
        }
        return found
    }

    /// The part of `text` that belongs to a link starting where it starts.
    public static func trimmed(_ text: Substring) -> Substring {
        var open: [Unicode.Scalar] = []
        let scalars = text.unicodeScalars
        var end = scalars.startIndex
        scan: while end < scalars.endIndex, scalars[end].isASCII {
            switch scalars[end] {
            case "(", "[": open.append(scalars[end])
            case ")": if open.popLast() != "(" { break scan }
            case "]": if open.popLast() != "[" { break scan }
            default: break
            }
            end = scalars.index(after: end)
        }
        while end > scalars.startIndex {
            let last = scalars.index(before: end)
            guard ".,;:!?'\"*([".unicodeScalars.contains(scalars[last]) else { break }
            end = last
        }
        return text[..<end]
    }

    private static func url(_ link: Substring) -> URL? {
        let hasScheme = link.lowercased().hasPrefix("http")
        guard let url = URL(string: hasScheme ? String(link) : "http://\(link)"), url.host?.isEmpty == false else { return nil }
        return url
    }

    /// Whether `label`, the text of a link to `url`, is that address itself: a link some parser
    /// found in the text, where `[label](url)` is one its author made.
    public static func isAutolink(_ label: String, to url: URL) -> Bool {
        let lower = label.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("www.") else { return false }
        func plain(_ text: String) -> String { text.removingPercentEncoding ?? text }
        let target = plain(url.absoluteString)
        return target == plain(label) || target == "http://" + plain(label)
    }

    /// Whether `url` is a web page, which opens in the app; anything else is the system's.
    public static func isWebPage(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host?.isEmpty == false
    }
}
