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
        let had = last
        guard let answer = try await client.feedChanges(since: had?.revision) else {
            (last, refused) = (nil, Date())
            return try await client.feedListing()
        }
        var whole = answer.applied(to: had)
        if whole == nil {
            // Changes to a listing that is not the one asked about: all of it, then.
            whole = try await client.feedChanges(since: nil)?.applied(to: nil)
        }
        last = whole
        return whole
    }
}

extension HerdrClient.FeedListing {
    /// The whole listing, from this answer and the listing it was asked with.
    func applied(to had: Self?) -> Self? {
        guard let since else { return cards == nil ? nil : self }
        guard let had, had.revision == since, let kept = had.cards else { return nil }
        func name(_ source: String, _ id: String) -> String { FeedThreads.exact(source) + "/" + FeedThreads.exact(id) }
        let replaced = Set((cards ?? []).map { name($0.source, $0.id) } + (gone ?? []).map { name($0.source, $0.id) })
        var whole = self
        whole.cards = (cards ?? []) + (replaced.isEmpty ? kept : kept.filter { !replaced.contains(name($0.source, $0.id)) })
        (whole.since, whole.gone) = (nil, nil)
        return whole
    }
}
