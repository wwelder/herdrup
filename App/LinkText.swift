import HerdrKit
import SwiftUI

extension AttributedString {
    /// Links the web addresses in the text by `WebLink`'s rule, in place of the links a Markdown
    /// parser found by its own (it runs over CJK text and full-width punctuation). A link its
    /// author made, `[label](url)`, is kept. Code is left alone unless `inCode`.
    mutating func linkWebAddresses(inCode: Bool = false) {
        let auto = runs[\.link].filter { url, range in
            url.map { WebLink.isAutolink(String(self[range].characters), to: $0) } ?? false
        }.map(\.1)
        for range in auto { self[range].link = nil }
        let text = String(characters)
        for match in WebLink.matches(in: text) {
            guard let range = Range(match.range, in: self),
                  !self[range].runs.contains(where: { run in
                      run.link != nil || (!inCode && run.inlinePresentationIntent?.contains(.code) == true)
                  }) else { continue }
            self[range].link = match.url
        }
    }
}

/// A plain string as an `AttributedString` with its links tappable, tinted. SwiftUI's `Text` does
/// NOT auto-link a plain `String`, so Gram message bodies run through this (a tap opens the URL via
/// the `openURL` environment). Web addresses are found by `WebLink`; NSDataDetector adds what has
/// no scheme (mail addresses, `example.com`).
///
/// Called from row bodies, which re-run on every page render, so the answer is cached by
/// (text, tint) and the detector is built once: a re-render costs a cache lookup, not a scan.
func linkified(_ text: String, tint: Color = Palette.brand) -> AttributedString {
    let key = LinkifiedCache.Key(text: text, tint: tint)
    if let hit = LinkifiedCache.shared.object(forKey: key) { return hit.value }
    var attributed = AttributedString(text)
    attributed.linkWebAddresses()
    for match in LinkifiedCache.detector?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? [] {
        guard var url = match.url, var found = Range(match.range, in: text) else { continue }
        if WebLink.isWebPage(url) {
            // A bare host overruns as an address does. One with a scheme is WebLink's to find.
            let host = WebLink.trimmed(text[found])
            guard !host.contains("://"), host.contains("."), let web = URL(string: "http://\(host)") else { continue }
            (url, found) = (web, host.startIndex..<host.endIndex)
        }
        guard let range = Range(found, in: attributed),
              !attributed[range].runs.contains(where: { $0.link != nil }) else { continue }
        attributed[range].link = url
    }
    // Tint the link runs so they read as links. Other text keeps what the surrounding Text sets.
    for run in attributed.runs where run.link != nil {
        attributed[run.range].foregroundColor = tint
    }
    LinkifiedCache.shared.setObject(LinkifiedCache.Box(attributed), forKey: key)
    return attributed
}

/// The shared link detector and the (text, tint) → linkified answer cache behind `linkified`.
private enum LinkifiedCache {
    /// Built once. NSDataDetector (an NSRegularExpression) is immutable and thread-safe.
    static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// Bounded so a long scroll through history cannot grow it without limit; NSCache also
    /// drops entries under memory pressure. A miss only re-detects.
    static let shared: NSCache<Key, Box> = {
        let cache = NSCache<Key, Box>()
        cache.countLimit = 2000
        return cache
    }()

    final class Key: NSObject {
        let text: String
        let tint: Color
        init(text: String, tint: Color) {
            self.text = text
            self.tint = tint
        }
        override var hash: Int {
            var hasher = Hasher()
            hasher.combine(text)
            hasher.combine(tint)
            return hasher.finalize()
        }
        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? Key else { return false }
            return text == other.text && tint == other.tint
        }
    }

    final class Box {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }
}
