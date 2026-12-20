/// How a card's buttons are laid out so every label is read whole, never cut to "…".
/// `.flow`: a few short buttons as pills that wrap onto a new row when they run out of room.
/// `.stacked`: one full-width, left-aligned row per button, its label wrapping over as many
/// lines as it needs: for long or multi-line labels and for cards with many choices.
public enum FeedActionLayout: Equatable, Sendable {
    case flow, stacked

    /// One label this wide (in `displayWidth` units: 10 CJK characters, 20 ASCII) stacks.
    static let longLabel = 20
    /// The labels together wider than this no longer sit side by side on a phone's card.
    static let compactRow = 26

    public init(labels: [String]) {
        let widths = labels.map(Self.displayWidth)
        self = labels.count >= 3 || widths.contains { $0 >= Self.longLabel } || widths.reduce(0, +) > Self.compactRow
            || labels.contains { $0.contains(where: \.isNewline) }
            ? .stacked : .flow
    }

    /// Columns `text` takes in a monospace terminal: 2 for a wide character (CJK, kana, hangul,
    /// fullwidth forms, emoji), 1 for anything else.
    // ponytail: one cutoff at U+2E80 instead of the full East Asian Width table; halfwidth
    // katakana and a few wide symbols below it are counted wrong, which only nudges the cutoffs.
    public static func displayWidth(_ text: String) -> Int {
        text.reduce(0) { sum, character in
            sum + (character.unicodeScalars.contains { $0.value >= 0x2E80 } ? 2 : 1)
        }
    }
}
