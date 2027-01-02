import UIKit
import XCTest

/// The Unified Feed (#106) over the `feed` mock listing (FeedMock): the four buckets in the
/// owner's order and no Board, a card's timeline with its (text) discussion, every bucket newest
/// event first, search, and a new card shown at once.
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
        let headers = ["feed-bucket-needsYou", "feed-bucket-blocked", "feed-bucket-moving"].map { element(app, $0) }
        for header in headers { XCTAssertTrue(header.waitForExistence(timeout: 5), "\(header) missing") }
        let ys = headers.map(\.frame.minY)
        XCTAssertEqual(ys, ys.sorted(), "buckets are not in the owner's order: \(ys)")
        // The last bucket may be below the fold on a phone, under the search field.
        let settled = element(app, "feed-bucket-settled")
        if !settled.exists { app.swipeUp() }
        XCTAssertTrue(settled.waitForExistence(timeout: 5), "feed-bucket-settled missing")
        XCTAssertLessThan(headers[2].frame.minY, settled.frame.minY, "已读与完成 is not last")
        app.swipeDown()
        // The kept first round folds into its card: one row for the re-opened card.
        XCTAssertTrue(element(app, "feed-ask-mock-machine|fleet/q-release").exists)
        XCTAssertFalse(element(app, "feed-ask-mock-machine|fleet/q-release/ans-1").exists)
        XCTAssertTrue(labelled(app, "你回答「批准").exists,
                      "the previous round's line is not on the card")
        // A card that offers only choices (no `input`) has its buttons and a reply field, which
        // opens the card with the keyboard up.
        XCTAssertTrue(app.buttons["批准"].firstMatch.exists, "the card's buttons are gone")
        let field = app.buttons["输入回复或补充说明…"].firstMatch
        XCTAssertTrue(field.exists, "a card with only choices has no reply field")
        // The Board is gone from the tab bar and the sidebar alike.
        XCTAssertFalse(app.buttons["Board"].exists, "a Board tab is still there")
        XCTAssertFalse(app.staticTexts["Board"].exists, "a Board section is still there")
        attach(app, "unified-feed-buckets")
        field.tap()
        XCTAssertTrue(element(app, "feed-reply-field").waitForExistence(timeout: 10), "the reply field did not open the card")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "the card opened without the keyboard")
    }

    /// A settled card's row swipes: to the left for its star, to the right for read or unread.
    func testASettledCardsRowSwipes() {
        let app = launch()
        let header = element(app, "feed-bucket-settled")
        for _ in 0..<4 where !(header.exists && header.frame.minY < app.frame.height * 0.6) { app.swipeUp() }
        let row = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: app.frame.width * 0.8, dy: header.frame.maxY + 50))
        row.press(forDuration: 0.05, thenDragTo: row.withOffset(CGVector(dx: -120, dy: 0)))
        // A star is kept between runs, so the row may offer to take it back.
        let star = app.buttons.matching(NSPredicate(format: "label IN {'Star', 'Unstar'}")).firstMatch
        XCTAssertTrue(star.waitForExistence(timeout: 5), "no star under the row")
        attach(app, "feed-row-swiped")
        star.tap()
        XCTAssertTrue(star.waitForNonExistence(timeout: 5), "the row did not close")
    }

    /// A link ends before full-width punctuation, and opens over the app.
    func testALinkInACardOpensInTheApp() {
        let app = launch()
        app.open(URL(string: "herdrup://feed/fleet/q-release?generation=g2")!)
        let link = app.links["http://localhost:8653/"].firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 20), "the link is not the address alone")
        attach(app, "card-link")
        link.tap()
        let done = app.buttons.matching(NSPredicate(format: "label IN {'Done', 'Close'}")).firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 15), "no in-app browser")
        XCTAssertEqual(app.state, .runningForeground, "the link left the app")
        attach(app, "in-app-browser")
        // A touch on the screen: `done.tap()` does not reach the button of Safari's own process.
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: done.frame.midX, dy: done.frame.midY)).tap()
        XCTAssertTrue(link.waitForExistence(timeout: 10), "Done did not return to the card")
    }

    /// A link that names a card goes the way of a notification's tap (`PushCenter.pendingFeed`).
    /// The page takes an answer and a message there and then, without the Feed in between.
    func testATappedNotificationOpensTheCardToAnswer() {
        let app = launch()
        for link in ["herdrup://feed/fleet/q-release?generation=g2", "herdrup://feed/fleet/q-release"] {
            app.open(URL(string: link)!)
            let reply = element(app, "feed-reply-field")
            XCTAssertTrue(reply.waitForExistence(timeout: 20), "\(link): the page takes no answer")
            XCTAssertTrue(app.buttons["批准"].firstMatch.exists, "\(link): no buttons")
            XCTAssertTrue(element(app, "feed-mode").exists, "\(link): no Decide / Discuss")
            XCTAssertFalse(app.buttons["Open the Feed"].exists, "\(link): still sends the owner to the Feed")
        }
        attach(app, "notification-card-answers")
        // An answered card: to read, and to follow up on.
        app.open(URL(string: "herdrup://feed/fleet/q-release?generation=g1")!)
        XCTAssertTrue(labelled(app, "Ship HerdrUp 1.8 to TestFlight?").waitForExistence(timeout: 20))
        XCTAssertFalse(element(app, "feed-reply-field").exists, "an answered card takes another answer")
        XCTAssertFalse(app.buttons["Open the Feed"].exists)
        // Asked again since: the card as it is now, to read.
        app.open(URL(string: "herdrup://feed/fleet/q-release?generation=g0")!)
        XCTAssertTrue(app.buttons["Open the Feed"].waitForExistence(timeout: 20), "a stale notification takes an answer")
        XCTAssertFalse(element(app, "feed-reply-field").exists)
        attach(app, "notification-card-gone")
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
        // The reply is the card's draft, not the bar's: it outlives a turn in Discuss.
        let reply = element(app, "feed-reply-field")
        reply.tap()
        reply.typeText("Ship it after lunch")
        mode.buttons["讨论 · Discuss"].tap()
        mode.buttons["决定 · Decide"].tap()
        XCTAssertEqual(element(app, "feed-reply-field").value as? String, "Ship it after lunch", "the reply was lost")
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

    /// A reply lights its card and the row over the buckets, until the card is opened.
    func testANewReplyLightsItsCardUntilOpened() {
        let app = launch()
        let row = element(app, "feed-new-replies")
        XCTAssertTrue(row.waitForExistence(timeout: 5), "no row over the buckets")
        XCTAssertTrue(row.label.contains("3 张卡片有新回复"), row.label)
        attach(app, "new-reply-badges-top")
        let moving = element(app, "feed-work-q-moving"), index = element(app, "feed-work-q-index")
        for _ in 0..<4 where !(index.exists && index.isHittable) { app.swipeUp() }
        XCTAssertTrue(moving.label.contains("新回复"), moving.label)
        XCTAssertFalse(index.label.contains("新回复"), index.label)
        XCTAssertLessThan(moving.frame.minY, index.frame.minY, "the card just replied on is not first in its bucket")
        attach(app, "new-reply-badges-lower")
        moving.tap()
        XCTAssertTrue(labelled(app, "One bounce: a mistyped address.").waitForExistence(timeout: 10), "the reply is not on the card")
        attach(app, "new-reply-opened")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(moving.waitForExistence(timeout: 5))
        XCTAssertFalse(moving.label.contains("新回复"), "opening the card did not clear it: \(moving.label)")
        attach(app, "new-reply-cleared")
        for _ in 0..<4 where !(row.exists && row.isHittable) { app.swipeDown() }
        XCTAssertTrue(row.label.contains("2 张卡片有新回复"), row.label)
    }

    func testEveryBucketGoesByItsNewestEvent() {
        let app = launch()
        let vendor = element(app, "feed-work-q-vendor")
        let wait = element(app, "feed-work-q-wait")
        XCTAssertTrue(wait.waitForExistence(timeout: 5))
        // The block started 2 days ago is an event; the scheduled wait has none.
        XCTAssertLessThan(vendor.frame.minY, wait.frame.minY, "the card with an event is not above the one without")
        // No reordering by hand: the order is the cards' events.
        wait.press(forDuration: 1.2)
        XCTAssertFalse(app.buttons["Move up"].waitForExistence(timeout: 2), "Move up is still offered")
    }

    func testSearchFindsCardsInEveryBucket() {
        let app = launch()
        let search = element(app, "feed-search")
        XCTAssertTrue(search.waitForExistence(timeout: 5), "no search field")
        search.tap()
        search.typeText("vendor")
        XCTAssertTrue(element(app, "feed-work-q-vendor").waitForExistence(timeout: 5), "the match is not shown")
        XCTAssertFalse(element(app, "feed-work-q-moving").exists, "a card that does not match is shown")
        XCTAssertFalse(element(app, "feed-ask-mock-machine|fleet/q-release").exists, "a card that does not match is shown")
        attach(app, "unified-feed-search")
        element(app, "feed-search-clear").tap()
        XCTAssertTrue(element(app, "feed-ask-mock-machine|fleet/q-release").waitForExistence(timeout: 5), "clearing the search did not bring the feed back")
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
        if !labelled(app, "Rotate the staging certificates").waitForExistence(timeout: 3) { app.swipeUp() }
        XCTAssertTrue(labelled(app, "Rotate the staging certificates").waitForExistence(timeout: 5),
                      "the new card is not in the Feed")
        XCTAssertTrue(labelled(app, "等待接入").exists, "the new card does not say it waits to be taken on")
        // It takes a follow-up before any source takes it on.
        labelled(app, "Rotate the staging certificates").tap()
        let field = element(app, "feed-discuss-field")
        XCTAssertTrue(field.waitForExistence(timeout: 5), "no follow-up on a card that waits to be taken on")
        XCTAssertTrue(labelled(app, "等待接入").exists, "the opened card is not the one that waits")
        attach(app, "waiting-card-follow-up")
        field.tap()
        field.typeText("Include the wildcard one too")
        attach(app, "waiting-card-follow-up-typed")
        element(app, "feed-discuss-send").tap()
        XCTAssertTrue(labelled(app, "已送达").waitForExistence(timeout: 5), "the follow-up is not on the card")
        XCTAssertTrue(labelled(app, "Include the wildcard one too").exists)
        XCTAssertTrue(field.exists, "a second follow-up is not offered")
        attach(app, "waiting-card-follow-up-sent")
    }
}
