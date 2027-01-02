import Foundation

/// Reads one machine's feed again and again and is sent only what changed since the last time
/// (`feed.list_since`): a whole feed is megabytes, and most readings change nothing. What it
/// returns is always the whole listing. A herdr without the method serves `feed.list`.
public actor FeedReader {
    private var last: HerdrClient.FeedListing?
    /// When the machine's herdr was found not to know the method.
    private var refused: Date?

    public init() {}

    /// What `HerdrClient.feedListing` gives.
    public func read(_ client: HerdrClient) async throws -> HerdrClient.FeedListing? {
        // ponytail: an updated herdr is noticed up to ten minutes late, or at the next launch.
        if let refused, Date().timeIntervalSince(refused) < 600 { return try await client.feedListing() }
        // Changes to a listing that is not the one asked about are no use: all of it, then.
        for had in [last, nil] {
            guard let answer = try await client.feedChanges(since: had?.revision) else {
                (last, refused) = (nil, Date())
                return try await client.feedListing()
            }
            if let whole = answer.applied(to: had) {
                last = whole
                return whole
            }
        }
        throw APIError(code: "invalid_response", message: "the machine's feed could not be read")
    }
}

extension HerdrClient.FeedListing {
    /// The whole listing, from this answer and the listing it was asked with.
    func applied(to before: Self?) -> Self? {
        guard let since else { return cards == nil ? nil : self }
        guard let before, before.revision == since, let kept = before.cards else { return nil }
        func name(_ source: String, _ id: String) -> String { FeedThreads.exact(source) + "/" + FeedThreads.exact(id) }
        var changed = Dictionary(grouping: cards ?? []) { name($0.source, $0.id) }
        let gone = Set((gone ?? []).map { name($0.source, $0.id) })
        let had = Set(kept.map { name($0.source, $0.id) })
        // A card that changed keeps its place, which decides among cards of one date; a new
        // one goes on top, where its herdr lists it.
        var whole = self
        whole.cards = (cards ?? []).filter { !had.contains(name($0.source, $0.id)) } + kept.flatMap { card -> [FeedCardFile] in
            let name = name(card.source, card.id)
            if gone.contains(name) { return [] }
            guard let now = changed[name] else { return [card] }
            changed[name] = []  // two cards of one name are sent together
            return now
        }
        (whole.since, whole.gone) = (nil, nil)
        return whole
    }
}
