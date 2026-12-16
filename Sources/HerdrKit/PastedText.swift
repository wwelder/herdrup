import Foundation

/// The text that comes on the pasteboard beside a copied image.
public enum PastedText {
    /// Whether `text` is nothing but one web link: what "Copy Image" in a browser or a chat
    /// app puts beside the image. Then the image is what was copied; anything more is text
    /// the reader wants (a selection from a page that has images in it).
    public static func isOnlyALink(_ text: String?) -> Bool {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              !text.contains(where: \.isWhitespace),
              let link = URLComponents(string: text),
              ["http", "https"].contains(link.scheme?.lowercased() ?? ""),
              let host = link.host, isHost(host) else { return false }
        // A port that is written must parse and be in range.
        if link.rangeOfPort != nil {
            guard let port = link.port, (1...65_535).contains(port) else { return false }
        }
        return true
    }

    /// A DNS name (letters of any script, digits, hyphens; at most 253 characters, labels at
    /// most 63) or a dotted IPv4 address.
    // ponytail: no IPv6 literal hosts; a copied image's link is a name.
    private static func isHost(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard host.count <= 253, !labels.isEmpty, labels.allSatisfy({ !$0.isEmpty && $0.count <= 63 }) else {
            return false
        }
        if labels.allSatisfy({ $0.allSatisfy(\.isNumber) }) {
            return labels.count == 4 && labels.allSatisfy { Int($0).map { (0...255).contains($0) } ?? false }
        }
        return labels.allSatisfy { label in
            !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
        }
    }
}
