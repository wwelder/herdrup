import XCTest

/// The Unified Feed (#106) over the `feed` mock listing (FeedMock): the four buckets in the
/// owner's order and no Board, a card's timeline with its (text) discussion, and workstreams
/// in the publisher's priority order.
final class UnifiedFeedTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    /// Any element whose label holds `text`: a history row reads as one element.
    private func labelled(_ app: XCUIApplication, _ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication.launched(mock: "feed")
        XCTAssertTrue(element(app, "feed-bucket-needsYou").waitForExistence(timeout: 20), "the Feed did not open on its buckets")
        return app
    }

    func testFourBucketsInOrderAndNoBoard() {
        let app = launch()
        let headers = ["feed-bucket-needsYou", "feed-bucket-blocked", "feed-bucket-moving", "feed-bucket-settled"]
            .map { element(app, $0) }
        for header in headers { XCTAssertTrue(header.waitForExistence(timeout: 5), "\(header) missing") }
        let ys = headers.map(\.frame.minY)
        XCTAssertEqual(ys, ys.sorted(), "buckets are not in the owner's order: \(ys)")
        // The kept first round folds into its card: one row for the re-opened card.
        XCTAssertTrue(element(app, "feed-ask-mock-machine|fleet/q-release").exists)
        XCTAssertFalse(element(app, "feed-ask-mock-machine|fleet/q-release/ans-1").exists)
        XCTAssertTrue(labelled(app, "你回答「批准").exists,
                      "the previous round's line is not on the card")
        // The Board is gone from the tab bar and the sidebar alike.
        XCTAssertFalse(app.buttons["Board"].exists, "a Board tab is still there")
        XCTAssertFalse(app.staticTexts["Board"].exists, "a Board section is still there")
        attach(app, "unified-feed-buckets")
    }

    func testReaderShowsTheTimelineAndDiscussesWithoutDeciding() {
        let app = launch()
        element(app, "feed-ask-mock-machine|fleet/q-release").tap()
        let history = element(app, "feed-history")
        XCTAssertTrue(history.waitForExistence(timeout: 10), "no 历史与进展 on the card")
        XCTAssertTrue(element(app, "feed-work-panel").exists, "no work panel")
        XCTAssertTrue(labelled(app, "Why did round 1 wait a day?").exists, "the owner's message is not in the card")
        XCTAssertTrue(labelled(app, "已回复").exists, "the agent's reply does not mark the message")
        attach(app, "unified-feed-reader")

        // Decide and Discuss are separate modes; a discussion sends no answer.
        let mode = element(app, "feed-mode")
        XCTAssertTrue(mode.waitForExistence(timeout: 5))
        mode.buttons["讨论 · Discuss"].tap()
        let field = element(app, "feed-discuss-field")
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        XCTAssertFalse(element(app, "feed-attach").exists, "images on a discussion wait for herdr's uploads (#106 part B)")
        field.tap()
        field.typeText("Can the Mac build wait until tomorrow?")
        element(app, "feed-discuss-send").tap()
        XCTAssertTrue(labelled(app, "Can the Mac build wait until tomorrow?").waitForExistence(timeout: 5),
                      "the message did not land in the card")
        XCTAssertTrue(mode.exists, "the card stopped waiting for a decision after a discussion turn")
        attach(app, "unified-feed-discussed")
    }

    func testWorkstreamsGoByThePublishersPriority() {
        let app = launch()
        let vendor = element(app, "feed-work-q-vendor")
        let wait = element(app, "feed-work-q-wait")
        XCTAssertTrue(wait.waitForExistence(timeout: 5))
        XCTAssertLessThan(vendor.frame.minY, wait.frame.minY, "#2 is not above #3")
        // Reorder and new cards wait for herdr's feed.order and feed.create (#106 part B).
        XCTAssertFalse(element(app, "feed-new-card").exists, "a New card button is there before herdr takes feed.create")
    }
}
