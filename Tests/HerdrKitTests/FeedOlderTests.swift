import XCTest
@testable import HerdrKit

/// The cards a machine no longer lists, page by page (`feed.older`).
final class FeedOlderTests: XCTestCase {
    private func page(_ ids: [String], title: String = "t", before: String? = nil) throws -> HerdrClient.FeedListing {
        let cards = ids.map { ["source": "fleet", "id": $0, "read": false,
                               "card": #"{"title":"\#(title)","date":"2026-12-01T00:00:00Z","work":{"state":"moving"}}"#] as [String: Any] }
        var answer: [String: Any] = ["type": "feed_older", "cards": cards]
        answer["before"] = before
        return try JSONDecoder().decode(HerdrClient.FeedListing.self, from: JSONSerialization.data(withJSONObject: answer))
    }

    func testPagesFollowOneAnotherAndWhatIsListedWins() throws {
        var older = FeedOlder(asOf: 3)
        try older.add(page(["a", "b"], before: "x"), machine: "m")
        XCTAssertEqual(older.before, "x")
        try older.add(page(["b", "c", "caf\u{e9}", "cafe\u{301}"]), machine: "m")
        XCTAssertFalse(older.more)
        // No card twice, and herdr tells names apart by their bytes.
        XCTAssertEqual(older.entries.map(\.cardID).count, 5)
        // A card listed again, readable or not, is gone from here for good.
        older.drop([FeedOlder.name("fleet", "a"), FeedOlder.name("fleet", "caf\u{e9}")])
        XCTAssertEqual(older.entries.map { Array($0.cardID.utf8) }, ["b", "c", "cafe\u{301}"].map { Array($0.utf8) })
        // What can't be read is said, until the card is listed.
        let broken = FeedCardFile(source: "fleet", id: "x", card: "{", reply: nil, error: nil)
        older.add(HerdrClient.FeedListing(cards: [broken]), machine: "m")
        XCTAssertEqual(older.unreadable, ["fleet/x: not a JSON card"])
        older.drop([FeedOlder.name(broken)])
        XCTAssertEqual(older.unreadable, [])
    }

    /// An older round loaded under a question that is asked again brings its replies along.
    func testRepliesOnAnOlderRoundAreNotNew() throws {
        let day = Date(timeIntervalSince1970: 1_790_000_000)
        func round(_ id: String, _ text: String, older: Bool) throws -> FeedEntry {
            var entry = try FeedCards.entry(FeedCardFile(source: "fleet", id: id, card: #"{"title":"q"}"#, reply: nil, error: nil), machine: "m")
            entry.history = try JSONDecoder().decode([FeedStep].self, from: Data(#"[{"at":"2026-12-01T00:00:00Z","text":"\#(text)","kind":"reply","re":"1"}]"#.utf8))
            entry.older = older ? true : nil
            return entry
        }
        let seen = FeedRepliesSeen(since: day)
        let (live, old) = (try round("q", "now", older: false), try round("q/1700000000-00000000000000aa", "then", older: true))
        func new(_ entries: [FeedEntry]) -> [Int] { FeedThreads.threads(entries).map(seen.new) }
        XCTAssertEqual(new([live]), [1])
        XCTAssertEqual(new([old]), [0])
        XCTAssertEqual(new([live, old]), [1], "the live round's alone")
        // Nor does an older card stand before an answer its machine still lists.
        let (gone, kept) = (try round("q", "then", older: true), try round("q/1700000000-00000000000000aa", "now", older: false))
        XCTAssertEqual(FeedThreads.threads([gone, kept]).map(\.head.cardID), [kept.cardID])
        XCTAssertEqual(new([gone, kept]), [1])
    }

    func testAnOlderCardIsHistoryWithItsWorkKept() throws {
        var older = FeedOlder()
        let card = #"{"title":"t","work":{"state":"blocked"}}"#
        older.add(HerdrClient.FeedListing(cards: [FeedCardFile(source: "fleet", id: "p", card: card, reply: nil, error: "why")]), machine: "m")
        try older.add(page(["a"]), machine: "m")
        XCTAssertEqual(Set(FeedThreads.threads(older.entries).map(\.bucket)), [.settled])
        XCTAssertNotNil(older.entries.last?.work, "its details stay for the reader")
    }
}
