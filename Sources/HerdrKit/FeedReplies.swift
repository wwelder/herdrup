import Foundation

// "新回复": which replies to the owner's questions this device has yet to show. A publisher
// replies with a `history` step (`kind` "reply", or a `re` naming the owner's message); its
// progress and notes are not replies, and would light every card all day.

extension FeedStep {
    public var isReply: Bool { (re != nil || kind == "reply") && by != "owner" }
}

/// How far the owner has seen each card's replies on this device. Kept across launches.
// ponytail: one date per card ever opened with a reply, never pruned (some 100 bytes each);
// a reply stamped no later than one already seen stays unlit. Per-reply marks if that shows.
public struct FeedRepliesSeen: Codable, Equatable, Sendable {
    /// Replies up to here count as seen on every card: when this device began to keep track,
    /// so the update does not light every old conversation.
    public let since: Date
    /// The newest reply seen on a card, by `FeedThread.key`.
    public private(set) var seen: [String: Date] = [:]

    public init(since: Date) { self.since = since }

    /// How many replies on the card the owner has yet to see.
    public func new(_ thread: FeedThread) -> Int {
        let last = max(since, seen[thread.key] ?? since)
        return thread.replies.filter { $0 > last }.count
    }

    /// The owner sees the card as it is now. A reply after this one is new again.
    public mutating func see(_ thread: FeedThread) {
        guard new(thread) > 0, let last = thread.replies.max() else { return }
        seen[thread.key] = last
    }
}
