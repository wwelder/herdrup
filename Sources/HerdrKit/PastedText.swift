import Foundation

/// The text that comes on the pasteboard beside a copied image.
public enum PastedText {
    /// Whether `text` is nothing but one web link: what "Copy Image" in a browser or a chat
    /// app puts beside the image. Then the image is what was copied; anything more is text
    /// the reader wants (a selection from a page that has images in it).
    public static func isOnlyALink(_ text: String?) -> Bool {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              !text.contains(where: \.isWhitespace),
              let scheme = URL(string: text)?.scheme?.lowercased() else { return false }
        return ["http", "https", "data", "blob"].contains(scheme)
    }
}
