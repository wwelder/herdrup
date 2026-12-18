import XCTest

/// The Unified Feed (#106) over the `feed` mock listing (FeedMock): the four buckets in the
/// owner's order and no Board, a card's timeline with its discussion, reorder, and the new-card
/// sheet. Runs on the iPhone simulator and the Mac Catalyst destination alike.
final class UnifiedFeedTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication.launched(mock: "feed")
        XCTAssertTrue(element(app, "feed-bucket-needsYou").waitForExistence(timeout: 20), "the Feed did not open on its buckets")
        return app
    }

    private func openMenu(_ target: XCUIElement) {
        #if targetEnvironment(macCatalyst)
        target.rightClick()
        #else
        target.press(forDuration: 1.2)
        #endif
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
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "你回答「批准")).firstMatch.exists,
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
        XCTAssertTrue(app.staticTexts["Why did round 1 wait a day?"].exists, "the owner's message is not in the card")
        XCTAssertTrue(app.staticTexts["已回复"].exists, "the agent's reply does not mark the message")
        attach(app, "unified-feed-reader")

        // Decide and Discuss are separate modes; a discussion sends no answer.
        let mode = element(app, "feed-mode")
        XCTAssertTrue(mode.waitForExistence(timeout: 5))
        mode.buttons["讨论 · Discuss"].tap()
        let field = element(app, "feed-discuss-field")
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Can the Mac build wait until tomorrow?")
        element(app, "feed-discuss-send").tap()
        XCTAssertTrue(app.staticTexts["Can the Mac build wait until tomorrow?"].waitForExistence(timeout: 5),
                      "the message did not land in the card")
        XCTAssertTrue(mode.exists, "the card stopped waiting for a decision after a discussion turn")
        attach(app, "unified-feed-discussed")
    }

    func testReorderMovesAWorkstreamUpInItsBucket() {
        let app = launch()
        let vendor = element(app, "feed-work-q-vendor")
        let wait = element(app, "feed-work-q-wait")
        XCTAssertTrue(wait.waitForExistence(timeout: 5))
        XCTAssertLessThan(vendor.frame.minY, wait.frame.minY, "fixture order: #2 above #3")
        openMenu(wait)
        let up = app.buttons["Move up"]
        XCTAssertTrue(up.waitForExistence(timeout: 5), "no Move up in the card's menu")
        XCTAssertTrue(app.buttons["调整优先级"].exists, "no 调整优先级 in the card's menu")
        up.tap()
        XCTAssertTrue(poll(5, every: 0.2) { wait.frame.minY < vendor.frame.minY }, "the card did not move up")
        attach(app, "unified-feed-reordered")
    }

    func testNewCardSheet() {
        let app = launch()
        element(app, "feed-new-card").tap()
        let title = element(app, "feed-create-title")
        XCTAssertTrue(title.waitForExistence(timeout: 5), "no new-card sheet")
        title.tap()
        title.typeText("Rotate the AutoDL key")
        XCTAssertTrue(element(app, "feed-create-send").isEnabled)
        XCTAssertTrue(element(app, "feed-attach").exists, "no image attach on a new card")
        attach(app, "unified-feed-new-card")
        element(app, "feed-create-send").tap()
        XCTAssertTrue(poll(5, every: 0.2) { !title.exists }, "the sheet did not close on Create")
    }
}
