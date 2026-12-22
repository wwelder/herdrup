import HerdrKit
import XCTest
@testable import Herdr

/// A draft belongs to one question, over one connection, for as long as it waits.
@MainActor
final class FeedDraftsTests: XCTestCase {
    private func key(_ title: String, connection: String = "a") throws -> FeedDrafts.Key {
        let card = FeedCardFile(source: "s", id: "q", card: #"{"title":"\#(title)","actions":[{"id":"ok","label":"OK"}]}"#,
                                reply: nil, error: nil, read: false, state: .unanswered, question: nil, receipt: nil, steps: nil)
        return FeedDrafts.Key(try FeedCards.entry(card, machine: "m1"), connection: connection)
    }

    func testADraftLastsWhileItsCardWaits() throws {
        let drafts = FeedDrafts()
        let card = try key("t")
        XCTAssertNil(drafts[card], "a card not listed as waiting has none")
        drafts.keep([card])
        let box = try XCTUnwrap(drafts[card])
        box.draft.answer = "half a reply"
        drafts.keep([card])
        XCTAssertTrue(drafts[card] === box, "a reading that lists it again keeps it")
        XCTAssertNil(drafts[try key("rewritten")])
        XCTAssertNil(drafts[try key("t", connection: "b")], "another machine under the same id")
    }

    func testTheSameCardAskedAgainStartsEmptyEvenWhileAPageHoldsTheOldDraft() throws {
        let drafts = FeedDrafts()
        let card = try key("t")
        drafts.keep([card])
        let page = try XCTUnwrap(drafts[card])
        page.draft.answer = "old"
        drafts.keep([])
        XCTAssertNil(drafts[card])
        drafts.keep([card])
        XCTAssertFalse(drafts[card] === page)
        XCTAssertEqual(drafts[card]?.draft.answer, "")
    }

    func testAnAnswerThatWentClearsOnlyWhatWasSent() {
        let box = FeedDraftBox()
        box.draft.answer = "sent"
        box.answered(typed: "sent", images: [])
        XCTAssertEqual(box.draft.answer, "")
        box.draft.answer = "written since"
        box.answered(typed: "sent", images: [])
        XCTAssertEqual(box.draft.answer, "written since")
    }
}
