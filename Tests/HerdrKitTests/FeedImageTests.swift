import XCTest
@testable import HerdrKit

final class FeedImageTests: XCTestCase {
    private let sha = String(repeating: "ab", count: 32)

    private func entry(images: String) throws -> FeedEntry {
        try FeedCards.entry(FeedCardFile(source: "kg", id: "c1",
                                         card: #"{"title":"Which?","actions":[{"id":"a","label":"A"}],"images":\#(images)}"#))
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
