import UIKit
import XCTest

/// The Unified Feed (#106) over the `feed` mock listing (FeedMock): the four buckets in the
/// owner's order and no Board, a card's timeline with its (text) discussion, workstreams in
/// the publisher's priority order with the owner's order over it, and a new card.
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
        // An image goes with it: pasted, shown on the bar, then in the card with the message.
        XCTAssertTrue(element(app, "feed-attach").exists, "no way to attach an image to a discussion")
        UIPasteboard.general.image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 30)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
        }
        let paste = app.buttons["Paste"].firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 5), "no Paste on the discussion bar")
        paste.tap()
        XCTAssertTrue(element(app, "feed-attachments").waitForExistence(timeout: 5), "the pasted image is not on the bar")
        field.tap()
        field.typeText("Can the Mac build wait until tomorrow?")
        element(app, "feed-discuss-send").tap()
        XCTAssertTrue(labelled(app, "Can the Mac build wait until tomorrow?").waitForExistence(timeout: 5),
                      "the message did not land in the card")
        let sent = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'feed-image-'")).firstMatch
        XCTAssertTrue(sent.waitForExistence(timeout: 5), "the message's image is not in the card")
        XCTAssertFalse(element(app, "feed-attachments").exists, "the image stayed on the bar after it went")
        XCTAssertTrue(mode.exists, "the card stopped waiting for a decision after a discussion turn")
        attach(app, "unified-feed-discussed")
    }

    func testWorkstreamsGoByThePublishersPriority() {
        let app = launch()
        let vendor = element(app, "feed-work-q-vendor")
        let wait = element(app, "feed-work-q-wait")
        XCTAssertTrue(wait.waitForExistence(timeout: 5))
        XCTAssertLessThan(vendor.frame.minY, wait.frame.minY, "#2 is not above #3")
        // The owner's order goes over it: #3 moved up stays above #2.
        wait.press(forDuration: 1.2)
        let up = app.buttons["Move up"]
        XCTAssertTrue(up.waitForExistence(timeout: 5), "no Move up on a workstream its herdr can order")
        up.tap()
        let moved = NSPredicate { _, _ in wait.frame.minY < vendor.frame.minY }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: moved, object: nil)], timeout: 5), .completed,
                       "#3 did not move above #2")
        attach(app, "unified-feed-reordered")
    }

    func testANewCardGoesToASourceOfTheMachine() {
        let app = launch()
        let new = element(app, "feed-new-card")
        XCTAssertTrue(new.waitForExistence(timeout: 5), "no New card on a herdr that takes feed.create")
        new.tap()
        let title = element(app, "feed-create-title")
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        let send = app.buttons["feed-create-send"].firstMatch
        XCTAssertFalse(send.isEnabled, "a card without a title can be sent")
        title.tap()
        title.typeText("Rotate the staging certificates")
        XCTAssertTrue(labelled(app, "fleet").exists, "the source is not the machine's fleet")
        attach(app, "unified-feed-new-card")
        XCTAssertTrue(send.isEnabled)
        send.tap()
        XCTAssertTrue(title.waitForNonExistence(timeout: 5), "the sheet stayed open after the card was sent")
    }
}
