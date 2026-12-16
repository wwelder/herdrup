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
              let host = link.host, isHostName(host),
              (link.port ?? 1) >= 1, (link.port ?? 1) <= 65_535 else { return false }
        return true
    }

    /// A DNS name or IPv4 address: dot-separated labels of letters, digits and hyphens.
    // ponytail: no IPv6 hosts; a copied image's link is a name.
    private static func isHostName(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        return !labels.isEmpty && labels.allSatisfy { label in
            !label.isEmpty && label.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }
}
