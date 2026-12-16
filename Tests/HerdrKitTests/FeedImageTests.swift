import XCTest
@testable import HerdrKit

final class FeedImageTests: XCTestCase {
    private let sha = String(repeating: "ab", count: 32)

    /// A card as `feed.list` gives it: `images` is herdr's list beside the card; `own`, if
    /// given, is the card's own `images` field.
    private func entry(images: String, own: String? = nil) throws -> FeedEntry {
        let card = #"{"title":"Which?","actions":[{"id":"a","label":"A"}]"# + (own.map { #","images":\#($0)"# } ?? "") + "}"
        let quoted = String(decoding: try JSONEncoder().encode(card), as: UTF8.self)
        let listed = #"{"source":"kg","id":"c1","card":\#(quoted),"images":\#(images)}"#
        return try FeedCards.entry(JSONDecoder().decode(FeedCardFile.self, from: Data(listed.utf8)))
    }

    /// Only the images herdr holds are shown. A card's own `images` field (from before images,
    /// a publisher's, or a copied card's) is never read, nor is it from a herdr that lists none.
    func testOnlyTheImagesHerdrListsAreShown() throws {
        let listed = #"[{"sha256":"\#(sha)","mime":"image/png","size":10,"name":"shot.png"}]"#
        let other = #"[{"sha256":"\#(String(repeating: "cd", count: 32))","mime":"image/png","size":5,"name":"own.png"}]"#
        XCTAssertNil(try entry(images: "[]", own: listed).images)
        XCTAssertNil(try FeedCards.entry(FeedCardFile(source: "kg", id: "c1",
                                                      card: #"{"title":"T","images":\#(listed)}"#)).images)
        XCTAssertEqual(try entry(images: listed, own: other).images?.map(\.sha256), [sha])
    }

    func testACardShowsItsWellFormedImages() throws {
        let card = try entry(images: #"[{"sha256":"\#(sha)","mime":"image/png","size":10,"name":"dir/shot.png"}]"#)
        XCTAssertEqual(card.images, [FeedImage(sha256: sha, mime: "image/png", size: 10, name: "shot.png")])
        XCTAssertEqual(card.images?.first?.fileExtension, "png")
    }

    func testMalformedImagesAreLeftOutAndTheCardStillShows() throws {
        let images = #"""
        [{"sha256":"../x","mime":"image/png","size":10,"name":"a"},
         {"sha256":"\#(sha)","mime":"text/html","size":10,"name":"b"},
         {"sha256":"\#(sha)","mime":"image/png","size":99999999,"name":"c"},
         {"sha256":"\#(sha)","mime":"image/png","size":0,"name":"d"},
         {"url":"https://example.com/x.png"}, 7]
        """#
        let card = try entry(images: images)
        XCTAssertNil(card.images)
        XCTAssertEqual(card.title, "Which?")
        XCTAssertNil(try entry(images: #""nope""#).images)
        let many = (0..<6).map { #"{"sha256":"\#(String(repeating: "a\($0)", count: 32))","mime":"image/jpeg","size":5,"name":"x"}"# }
        XCTAssertEqual(try entry(images: "[" + many.joined(separator: ",") + "]").images?.count, FeedImage.maxPerCard)
        let twice = Array(repeating: #"{"sha256":"\#(sha)","mime":"image/jpeg","size":5,"name":"x"}"#, count: 2)
        XCTAssertEqual(try entry(images: "[" + twice.joined(separator: ",") + "]").images?.count, 1, "each image once")
    }

    func testHistorySavedBeforeImagesStillReadsAndCompares() throws {
        let plain = try FeedCards.entry(FeedCardFile(source: "kg", id: "c1", card: #"{"title":"T"}"#))
        var saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(plain)) as! [String: Any]
        saved.removeValue(forKey: "images")
        let old = try JSONDecoder().decode(FeedEntry.self, from: JSONSerialization.data(withJSONObject: saved))
        XCTAssertNil(old.images)
        XCTAssertEqual(old.shown, plain.shown)
        let pictured = try entry(images: #"[{"sha256":"\#(sha)","mime":"image/png","size":10,"name":"a"}]"#)
        XCTAssertNotEqual(pictured.shown, try entry(images: "[]").shown, "another image is another card")
    }

    func testAKeptAnswerAsksForItsQuestionsImages() throws {
        var answer = try FeedCards.entry(FeedCardFile(source: "kg", id: "q/1111-aa", card: #"{"title":"T"}"#))
        XCTAssertEqual(answer.questionID, "q")
        answer.question = FeedQuestion(id: "q2", generation: "g")
        XCTAssertEqual(answer.questionID, "q2")
        XCTAssertEqual(try FeedCards.entry(FeedCardFile(source: "kg", id: "ask-1", card: #"{"title":"T"}"#)).questionID, "ask-1")
    }
}
