import UIKit
import XCTest

/// The omp Chat view (#481 owner, #482 guest), against `ChatMockTransport` (the `chatview`
/// mock: herdr-app is an omp agent blocked on "Merge #305 and update the servers?",
/// keephair a Claude agent) and `GuestMockTransport` with the guest transcript
/// (`guestchat`). Runs on iPhone and iPad alike.
final class ChatViewTests: XCTestCase {

    override func setUp() { continueAfterFailure = false }

    /// `HERDR_MOCK_STILL` keeps every agent off "working" and `HERDR_STEADY_CARET` stops the
    /// hidden terminal's caret: a working spinner, a pulse or a blinking caret never lets
    /// XCUITest's idle wait finish (a minute per action). `still: false` keeps the working
    /// agents.
    private func launch(_ mock: String, _ environment: [String: String] = [:], still: Bool = true) -> XCUIApplication {
        var quiet = ["HERDR_STEADY_CARET": "1"]
        if still { quiet["HERDR_MOCK_STILL"] = "1" }
        return XCUIApplication.launched(mock: mock, environment: quiet.merging(environment) { _, new in new })
    }

    private func openAgent(_ name: String, in app: XCUIApplication) {
        let row = app.staticTexts[name].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 12), "the home should list \(name)")
        row.tap()
    }

    private func turns(_ chat: XCUIElement) -> Int {
        Int((chat.value as? String ?? "").replacingOccurrences(of: "turns=", with: "")) ?? -1
    }

    /// The last on-screen button identified `id` (the chat is a plain stack: older turns'
    /// rows exist above the viewport too).
    private func visibleButton(_ id: String, in app: XCUIApplication) -> XCUIElement? {
        var found: XCUIElement?
        _ = poll(8, every: 0.3) {
            let all = app.buttons.matching(identifier: id).allElementsBoundByIndex
            found = all.last(where: { $0.isHittable })
            return found != nil
        }
        return found
    }

    // MARK: - Owner

    // MARK: Up arrow to my previous message (owner decision 2026-11-06)

    /// `HERDR_MOCK_CHAT_ORIGINS=some`: on the newest page only the newest prompt is the owner's
    /// (the CI question and questions 38 and 40 are someone else's, 39 a guest's). The up arrow
    /// skips them, loads the older page and lands on question 37, the owner's previous message.
    func testUpArrowJumpsToMyPreviousMessageAcrossAnOlderPage() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_ORIGINS": "some"])
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")
        let first = turns(chat)
        let up = app.buttons["chat-jump-previous-mine"]
        XCTAssertTrue(up.waitForExistence(timeout: 8), "an owner turn is above (or older pages remain)")

        let target = app.staticTexts["Synthetic question 37: is check 37 green?"].firstMatch
        let skipped = ["Synthetic question 40: is check 40 green?", "Synthetic question 39: is check 39 green?",
                       "Synthetic question 38: is check 38 green?", "Is the herdr fork's CI running again?"]
        func onScreen(_ element: XCUIElement) -> Bool {
            element.exists && !element.frame.isEmpty && chat.frame.contains(CGPoint(x: element.frame.midX, y: element.frame.minY + 1))
        }
        // The newest prompt may be above the screen (a tap lands on it first), then question 37.
        var landed = false
        for _ in 0..<2 where !landed {
            up.tap()
            landed = poll(8, every: 0.3) { onScreen(target) }
        }
        XCTAssertTrue(landed, "the up arrow should reach question 37, past the other and guest turns")
        XCTAssertGreaterThan(turns(chat), first, "question 37 is on an older page, which the tap loaded")
        XCTAssertLessThan(target.frame.minY - chat.frame.minY, chat.frame.height / 3,
                          "the jump puts the owner's message at the top of the chat")
        for text in skipped {
            let element = app.staticTexts[text].firstMatch
            XCTAssertFalse(element.exists && onScreen(element) && abs(element.frame.minY - target.frame.minY) < 1,
                           "never a jump to \(text)")
        }
        attach(app, "chat-previous-mine")
        XCTAssertTrue(app.buttons["chat-jump-latest"].waitForExistence(timeout: 4), "the down arrow comes back")
    }

    /// Review 18e5a606c8b8d005 F1: on the iPad the corner up arrow lies in the column's right
    /// resize band (a 44 pt full-height drag target) whenever the column fills the chat, as the
    /// default Wide does here. A tap on the arrow's centre must jump, not start a resize.
    func testUpArrowOverTheIPadColumnEdgeStillJumps() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "the column resizer exists on regular width only")
        let app = launch("chatview", ["HERDR_MOCK_CHAT_ORIGINS": "some"])
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")
        let up = app.buttons["chat-jump-previous-mine"]
        XCTAssertTrue(up.waitForExistence(timeout: 8))
        let handle = app.descendants(matching: .any)["chat-width-handle-right"].firstMatch
        XCTAssertTrue(handle.waitForExistence(timeout: 5))
        // The case under test: the arrow's centre is inside the handle's band.
        XCTAssertTrue(handle.frame.contains(CGPoint(x: up.frame.midX, y: up.frame.midY)),
                      "precondition: the arrow (\(up.frame)) sits in the resize band (\(handle.frame))")

        let target = app.staticTexts["Synthetic question 37: is check 37 green?"].firstMatch
        let column = app.descendants(matching: .any)["chat-column"].firstMatch
        let width = column.exists ? column.frame.width : 0
        var landed = false
        // As on the iPhone: the first tap may stop at the newest prompt above the screen.
        for _ in 0..<2 where !landed {
            up.tap()
            landed = poll(8, every: 0.3) { target.exists && chat.frame.intersects(target.frame) }
        }
        attach(app, "chat-previous-mine-ipad")
        XCTAssertTrue(landed, "a tap on the arrow should jump to question 37, not grab the column edge")
        if column.exists { XCTAssertEqual(column.frame.width, width, accuracy: 0.5, "the tap must not resize the column") }
    }

    /// Review 18e58482c5fdb8ca F1: after the up arrow reached question 38, search moved the
    /// chat down to the CI question. Once search closes, the next tap goes to the owner's
    /// message just above what is on screen (question 40 or 39, both loaded), not on from
    /// question 38 to 37, which the old code fetched an older page for.
    func testUpArrowAfterSearchStartsFromWhatIsOnScreen() {
        let app = launch("chatview")
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")
        let up = app.buttons["chat-jump-previous-mine"]
        XCTAssertTrue(up.waitForExistence(timeout: 8))
        func atTop(_ text: String) -> Bool {
            let element = app.staticTexts[text].firstMatch
            return element.exists && !element.frame.isEmpty
                && element.frame.minY >= chat.frame.minY - 1 && element.frame.minY - chat.frame.minY < chat.frame.height / 3
        }
        let q38 = "Synthetic question 38: is check 38 green?"
        var reached = false
        for _ in 0..<6 where !reached {
            up.tap()
            reached = poll(3, every: 0.3) { atTop(q38) }
        }
        XCTAssertTrue(reached, "the up arrow should step up to question 38 on the newest page")
        let loaded = turns(chat)

        app.buttons["terminal-find"].tap()
        let field = app.textFields["terminal-find-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("CI running again")
        expectation(for: NSPredicate(format: "label == %@", "1/1"), evaluatedWith: app.staticTexts["terminal-find-count"])
        waitForExpectations(timeout: 5)
        app.buttons["terminal-find"].tap()
        XCTAssertTrue(poll(5, every: 0.3) { !atTop(q38) }, "search moved the chat away from question 38")

        XCTAssertTrue(up.waitForExistence(timeout: 5))
        up.tap()
        let landed = poll(6, every: 0.3) {
            atTop("Synthetic question 40: is check 40 green?") || atTop("Synthetic question 39: is check 39 green?")
        }
        attach(app, "chat-previous-mine-after-search")
        XCTAssertTrue(landed, "the tap should land on the owner's message just above the screen")
        XCTAssertEqual(turns(chat), loaded, "no older page: question 37 was never the target")
    }

    /// Review 18e58fbbc4ef6e41 F2: the up arrow is waiting on an older page (held back 8 s) to
    /// reach question 37 when search opens. When the page lands, the chat stays where search left
    /// it: the old code went on to question 37. The term matches nothing: a match would pull the
    /// chat back to itself when the page lands and hide the stray jump (it did, CI 42297542162).
    func testSearchOpenedWhileTheUpArrowLoadsStopsTheJump() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_ORIGINS": "some", "HERDR_MOCK_CHAT_OLDER_DELAY": "8"])
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")
        let loaded = turns(chat)
        let up = app.buttons["chat-jump-previous-mine"]
        XCTAssertTrue(up.waitForExistence(timeout: 8))
        // The newest prompt may be above the screen (a tap lands on it first); the next tap then
        // fetches the older page. Find opens only once that fetch is under way (review 18e590a31540072c).
        var loading = false
        for _ in 0..<2 where !loading {
            up.tap()
            loading = poll(4, every: 0.2) { up.exists && (up.value as? String) == "Loading earlier messages" }
        }
        XCTAssertTrue(loading, "the up arrow should be fetching the held-back older page")

        app.buttons["terminal-find"].tap()
        let field = app.textFields["terminal-find-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("zebra quartz")
        // Past the typing pause, so the search has run (and found nothing to move to).
        Thread.sleep(forTimeInterval: 1.5)
        let q37 = app.staticTexts["Synthetic question 37: is check 37 green?"].firstMatch
        XCTAssertFalse(q37.exists && chat.frame.intersects(q37.frame), "question 37 is still on the held-back page")

        XCTAssertTrue(poll(15, every: 0.3) { self.turns(chat) > loaded }, "the held-back older page lands")
        // The old code's jump glides for about 0.3 s after the page lands.
        Thread.sleep(forTimeInterval: 1.5)
        attach(app, "chat-previous-mine-search-took-over")
        let shown = q37.exists && !q37.frame.isEmpty && chat.frame.intersects(q37.frame)
        XCTAssertFalse(shown, "search took over: the up arrow must not scroll to question 37")
        XCTAssertTrue(field.exists, "search is still open")
    }

    /// Codex review of #22 (P1): the up arrow is waiting on an older page (held back 8 s) when
    /// the reader drags the chat. The drag takes over: when the page lands, the chat is not
    /// pulled back to question 37.
    func testADragWhileTheUpArrowLoadsStopsTheJump() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_ORIGINS": "some", "HERDR_MOCK_CHAT_OLDER_DELAY": "8"])
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")
        let loaded = turns(chat)
        let up = app.buttons["chat-jump-previous-mine"]
        XCTAssertTrue(up.waitForExistence(timeout: 8))
        var loading = false
        for _ in 0..<2 where !loading {
            up.tap()
            loading = poll(4, every: 0.2) { up.exists && (up.value as? String) == "Loading earlier messages" }
        }
        XCTAssertTrue(loading, "the up arrow should be fetching the held-back older page")

        chat.swipeDown(velocity: .slow)
        let q37 = app.staticTexts["Synthetic question 37: is check 37 green?"].firstMatch
        XCTAssertTrue(poll(15, every: 0.3) { self.turns(chat) > loaded }, "the held-back older page lands")
        // A jump would glide for about 0.3 s after the page lands.
        Thread.sleep(forTimeInterval: 1.5)
        attach(app, "chat-previous-mine-drag-took-over")
        let shown = q37.exists && !q37.frame.isEmpty && chat.frame.intersects(q37.frame)
        XCTAssertFalse(shown, "the drag took over: the up arrow must not scroll to question 37")
    }

    /// `HERDR_MOCK_CHAT_ORIGINS=none`: every prompt but the newest is someone else's. The up arrow
    /// pages through the whole history, finds nothing to stop at, and hides.
    func testUpArrowHidesWhenNoEarlierMessageIsMine() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_ORIGINS": "none"])
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")
        let up = app.buttons["chat-jump-previous-mine"]
        XCTAssertTrue(up.waitForExistence(timeout: 8), "older pages remain, so the arrow shows")
        var hidden = false
        for _ in 0..<3 where !hidden {
            if up.exists { up.tap() }
            hidden = poll(10, every: 0.3) { !up.exists }
        }
        XCTAssertTrue(hidden, "with no earlier owner message and no history left, the up arrow hides")
        XCTAssertEqual(turns(chat), 42, "the whole history was searched (40 filler turns, the CI turn, the newest)")
        attach(app, "chat-previous-mine-none")
    }

    /// An omp agent opens in Chat by default; the switch flips to the terminal and back.
    func testOmpAgentOpensInChatAndSwitches() {
        let app = launch("chatview")
        openAgent("herdr-app", in: app)

        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 10), "an omp agent should open in Chat")
        XCTAssertTrue(app.buttons["chat-switch-chat"].isSelected, "Chat should be the selected segment")
        XCTAssertTrue(app.descendants(matching: .any)["chat-ask"].waitForExistence(timeout: 8),
                      "the pending question should show as a card")
        attach(app, "chat-owner")

        app.buttons["chat-switch-terminal"].tap()
        XCTAssertTrue(chat.waitForNonExistence(timeout: 6), "Terminal should hide the chat")
        XCTAssertTrue(app.buttons["chat-switch-terminal"].isSelected)
        attach(app, "chat-owner-terminal")

        app.buttons["chat-switch-chat"].tap()
        XCTAssertTrue(chat.waitForExistence(timeout: 6), "Chat should come back")
    }

    /// Leaving Chat while it still scrolls tears its scroll observer down mid-scroll. The
    /// observer used to report "scrolling ended" during that teardown, writing Chat's state
    /// inside SwiftUI's graph update: an exclusivity abort (TestFlight crash, 1.2.1 (238),
    /// `ScrollActivityObserver.Coordinator.stop` from `dismantleUIView`). Flick, switch to the
    /// terminal at once, several times; the app must stay up and Chat must come back.
    func testLeavingChatWhileItStillScrollsDoesNotCrash() {
        let app = launch("chatview")
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 10), "an omp agent should open in Chat")
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")
        for round in 0..<4 {
            if round.isMultiple(of: 2) { chat.swipeDown(velocity: .fast) } else { chat.swipeUp(velocity: .fast) }
            app.buttons["chat-switch-terminal"].tap()
            XCTAssertEqual(app.state, .runningForeground, "leaving Chat mid-scroll must not crash (round \(round))")
            XCTAssertTrue(chat.waitForNonExistence(timeout: 6), "Terminal should hide the chat")
            app.buttons["chat-switch-chat"].tap()
            XCTAssertTrue(chat.waitForExistence(timeout: 6), "Chat should come back (round \(round))")
        }
        XCTAssertEqual(app.state, .runningForeground)
    }

    /// A Claude agent has no Chat: no switch, the terminal as before.
    func testClaudeAgentHasNoSwitch() {
        let app = launch("chatview", still: false)
        openAgent("keephair", in: app)
        XCTAssertTrue(app.terminalSurface.waitForExistence(timeout: 10), "a Claude agent opens its terminal")
        XCTAssertFalse(app.buttons["chat-switch-chat"].exists, "only omp agents get the switch")
        XCTAssertFalse(app.descendants(matching: .any)["chat-view"].firstMatch.exists)
    }

    /// Settings shows the default (Chat); with Terminal chosen, omp agents open in the
    /// terminal, the switch still offering Chat.
    func testSettingsDefaultDecidesWhereOmpOpens() {
        let app = launch("chatview")
        let settings = app.buttons["Settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()
        if UIDevice.current.userInterfaceIdiom == .pad {
            // The split view's "Text & typing" page holds it on iPad.
            let page = app.buttons["Text & typing"].firstMatch
            XCTAssertTrue(page.waitForExistence(timeout: 6))
            page.tap()
        }
        let picker = app.segmentedControls["settings-omp-opens-in"]
        XCTAssertTrue(picker.waitForExistence(timeout: 6), "Settings should offer the omp default")
        XCTAssertTrue(picker.buttons["Chat"].isSelected, "Chat should be the default")
        picker.buttons["Terminal"].tap()
        XCTAssertTrue(picker.buttons["Terminal"].isSelected)
        attach(app, "chat-settings")

        let terminalFirst = launch("chatview", ["HERDR_MOCK_CHAT_OPENS_IN": "terminal"])
        openAgent("herdr-app", in: terminalFirst)
        let terminal = terminalFirst.buttons["chat-switch-terminal"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 10), "an omp agent still offers the switch")
        XCTAssertTrue(terminal.isSelected, "with Terminal the default, the page opens in the terminal")
        XCTAssertFalse(terminalFirst.descendants(matching: .any)["chat-view"].firstMatch.exists)
    }

    /// Settings › Picture in Picture: on by default (the behaviour before the switch), and
    /// the owner can turn it off (`TerminalPiP` then never starts).
    func testSettingsHasAPictureInPictureSwitchThatIsOnByDefault() {
        let app = launch("chatview")
        let settings = app.buttons["Settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()
        if UIDevice.current.userInterfaceIdiom == .pad {
            let page = app.buttons["Text & typing"].firstMatch
            XCTAssertTrue(page.waitForExistence(timeout: 6))
            page.tap()
        }
        let pip = app.switches["settings-pip"]
        for _ in 0..<6 where !pip.isHittable { app.swipeUp() }
        XCTAssertTrue(pip.waitForExistence(timeout: 6), "Settings should offer the PiP switch")
        XCTAssertEqual(pip.value as? String, "1", "PiP should be on by default")
        pip.switches.firstMatch.tap()
        XCTAssertTrue(poll(3, every: 0.2) { pip.value as? String == "0" }, "the switch should turn PiP off")
        attach(app, "pip-setting-off")
    }

    /// Off stays off once Picture in Picture has been up (the owner's report, 2026-12-05):
    /// leaving the pane closed its window but left a controller that iOS started again the
    /// next time the app was left, with the switch off and no pane in front. And on again
    /// works with no relaunch. PiP does not run on an iPhone simulator: iPad simulators only.
    func testPictureInPictureOffStaysOffOnceItHasBeenUp() throws {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_OPENS_IN": "terminal"])
        let window = XCUIApplication(bundleIdentifier: "com.apple.springboard").windows["Picture in Picture"]
        func leaveStartsIt() -> Bool {
            XCUIDevice.shared.press(.home)
            return window.waitForExistence(timeout: 5)
        }
        /// Back in the app, sets the switch and returns to Agents.
        func setSwitch(_ on: Bool) {
            app.activate()
            let settings = app.buttons["Settings"].firstMatch
            XCTAssertTrue(settings.waitForExistence(timeout: 10))
            settings.tap()
            let page = app.buttons["Text & typing"].firstMatch
            if UIDevice.current.userInterfaceIdiom == .pad, page.waitForExistence(timeout: 6) { page.tap() }
            let pip = app.switches["settings-pip"]
            for _ in 0..<6 where !pip.isHittable { app.swipeUp() }
            XCTAssertTrue(pip.waitForExistence(timeout: 6), "Settings should offer the PiP switch")
            let want = on ? "1" : "0"
            if pip.value as? String != want { pip.switches.firstMatch.tap() }
            XCTAssertTrue(poll(3, every: 0.2) { pip.value as? String == want })
            app.buttons["Agents"].firstMatch.tap()
        }

        openAgent("herdr-app", in: app)
        XCTAssertTrue(app.terminalSurface.waitForExistence(timeout: 10))
        sleep(2) // iOS starts PiP only once its controller has settled
        guard leaveStartsIt() else { throw XCTSkip("Picture in Picture does not run on this simulator") }

        setSwitch(false)
        if !app.terminalSurface.exists { openAgent("herdr-app", in: app) }
        XCTAssertFalse(leaveStartsIt(), "off: leaving the app should not start Picture in Picture")
        attach(XCUIScreen.main.screenshot(), "pip-off-after-leaving")

        setSwitch(true)
        if !app.terminalSurface.exists { openAgent("herdr-app", in: app) }
        sleep(2)
        XCTAssertTrue(leaveStartsIt(), "on again: leaving with the agent open should start it, with no relaunch")
    }

    /// Scrolling to the top loads older turns.
    func testScrollingUpLoadsOlderTurns() {
        let app = launch("chatview")
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")
        let first = turns(chat)
        var loaded = false
        for _ in 0..<12 where !loaded {
            chat.swipeDown(velocity: .fast)
            loaded = poll(2, every: 0.3) { self.turns(chat) > first }
        }
        XCTAssertTrue(loaded, "scrolling to the top should load an older page (had \(first) turns)")
    }

    /// #711, a regression from #672: `.background` unmounts the chat (`ScenePhase.mountsChat`).
    /// Its sheets were ChatView `@State` presented by ChatView, so a note open when the app went
    /// to the background was gone on return. The page keeps and presents them (`chatSheets`).
    func testOpenNoteSheetSurvivesABackgroundRoundTrip() {
        let app = launch("chatview")
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 10))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 }, "the newest page should load")

        let note = app.buttons["chat-note"].firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 8), app.debugDescription)
        for _ in 0..<8 where !note.isHittable { chat.swipeDown(velocity: .slow) }
        XCTAssertTrue(note.isHittable, "the newest turn's note card should come into view")
        note.tap()
        let sheet = app.descendants(matching: .any)["chat-note-sheet"].firstMatch
        let done = app.buttons["chat-note-done"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(done.exists)

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10))
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        XCTAssertTrue(sheet.waitForExistence(timeout: 5), "the note sheet stays open across the background")
        XCTAssertTrue(done.exists, "the same sheet, with its Done")

        done.tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(chat.waitForExistence(timeout: 10), "the chat remounted under the sheet")
    }

    /// The thought line and the steps line expand.
    func testThoughtAndStepsExpand() {
        let app = launch("chatview")
        openAgent("herdr-app", in: app)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 10))
        chat.swipeDown(velocity: .slow)

        guard let thought = visibleButton("chat-thought", in: app) else {
            return XCTFail("a work group on screen should show its thought")
        }
        thought.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat-thought-open"].waitForExistence(timeout: 4),
                      "tapping the thought should show it whole")

        guard let steps = visibleButton("chat-steps", in: app) else {
            return XCTFail("a work group on screen should summarise its steps")
        }
        steps.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat-steplist"].waitForExistence(timeout: 4),
                      "tapping the steps line should list them")
        attach(app, "chat-expanded")
    }

    /// Tapping an option answers the question; the card then shows the choice.
    func testAnsweringTheQuestion() {
        let app = launch("chatview")
        openAgent("herdr-app", in: app)
        let option = app.buttons["chat-ask-option-0"]
        XCTAssertTrue(option.waitForExistence(timeout: 10), "the owner should get answer buttons")
        option.tap()
        XCTAssertTrue(app.descendants(matching: .any)["chat-ask-chosen"].waitForExistence(timeout: 8),
                      "the card should show the answer")
        XCTAssertFalse(app.buttons["chat-ask-option-0"].exists, "an answered question offers no buttons")
    }

    /// A server that cannot answer through the UI sends the owner to the terminal.
    func testRefusedAnswerOffersTheTerminal() {
        let app = launch("chatview", ["HERDR_MOCK_CHAT_ANSWER": "ask_ui_not_found"])
        openAgent("herdr-app", in: app)
        let option = app.buttons["chat-ask-option-0"]
        XCTAssertTrue(option.waitForExistence(timeout: 10))
        option.tap()
        let terminal = app.buttons["chat-ask-terminal"]
        XCTAssertTrue(terminal.waitForExistence(timeout: 8), "a refusal should offer Answer in Terminal")
        terminal.tap()
        XCTAssertTrue(app.buttons["chat-switch-terminal"].isSelected, "Answer in Terminal should switch to it")
    }

    /// A message sent with a trailing space (an iOS keyboard suggestion adds one) is
    /// recorded trimmed by the agent; it must settle into ONE bubble, the transcript's, with
    /// no pending placeholder left beside it.
    func testSendWithTrailingSpaceReconcilesIntoOneBubble() throws {
        // Answered at launch: a blocked agent's reply goes to its menu as keys, not as a
        // prompt. Not `still`, so herdr-app keeps its working state.
        let app = launch("chatview", ["HERDR_MOCK_CHAT_ANSWERED": "Yes, merge and deploy"], still: false)
        openAgent("herdr-app", in: app)
        XCTAssertTrue(app.descendants(matching: .any)["chat-view"].firstMatch.waitForExistence(timeout: 10))
        let field = app.textViews["terminal-reply-input"]
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        field.tap()
        field.typeText("Ship the fix ")
        let send = try XCTUnwrap(visibleButton("terminal-send-button", in: app), "the reply should be sendable")
        send.tap()

        // The placeholder (with its receipt) shows first; the transcript's copy replaces it.
        let sent = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Ship the fix"))
        XCTAssertTrue(sent.firstMatch.waitForExistence(timeout: 10), "the chat should show the sent message")
        // The bubble's identifier also reaches its receipt text, so wait on the bubble itself.
        let placeholder = app.descendants(matching: .any).matching(identifier: "chat-outgoing-message").firstMatch
        XCTAssertTrue(placeholder.waitForNonExistence(timeout: 15),
                      "the local placeholder should be matched and removed: \(placeholder.exists ? placeholder.label : "")")
        for label in ["Sending…", "Accepted by agent", "Confirmation pending", "Not seen in chat · check Terminal"] {
            XCTAssertFalse(app.staticTexts[label].exists, "no \"\(label)\" placeholder may be left")
        }
        XCTAssertTrue(sent.firstMatch.waitForExistence(timeout: 5), "the transcript should show the sent message")
        XCTAssertEqual(sent.count, 1, "the message should show once, not twice")
    }

    // MARK: - Guest

    /// A shared omp agent on a host serving guests its transcript: the Chat tab, first;
    /// the question read-only; no note cards.
    func testGuestChatTabIsReadOnly() {
        let app = launch("guestchat")
        let tab = app.buttons["guest-tab-chat"]
        XCTAssertTrue(tab.waitForExistence(timeout: 12), "the guest should get a Chat tab")
        XCTAssertTrue(tab.isSelected, "Chat should be the guest's first tab")
        XCTAssertTrue(app.buttons["guest-tab-terminal"].exists)
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 8))
        XCTAssertTrue(app.descendants(matching: .any)["chat-ask-waiting"].waitForExistence(timeout: 8),
                      "the guest sees the question waiting for the owner")
        XCTAssertFalse(app.buttons["chat-ask-option-0"].exists, "a guest cannot answer")
        XCTAssertFalse(app.descendants(matching: .any)["chat-note"].exists, "guests see no note cards")
        attach(app, "chat-guest")

        app.buttons["guest-tab-terminal"].tap()
        XCTAssertTrue(chat.waitForNonExistence(timeout: 6))
        tab.tap()
        XCTAssertTrue(chat.waitForExistence(timeout: 6))
        let refused = app.descendants(matching: .any)["guest-forbidden-calls"].label
        XCTAssertFalse(refused.contains("agent.transcript"), "the transcript is on the guest allowlist: \(refused)")
    }

    /// A paused share (its agent not in the pane's foreground) still has its conversation in
    /// omp's session file: the Chat tab, the guest's first, loads it instead of spinning.
    func testGuestChatLoadsWhilePaused() {
        let app = launch("guestpaused", ["HERDR_MOCK_GUEST_CHAT": "1"])
        let tab = app.buttons["guest-tab-chat"]
        XCTAssertTrue(tab.waitForExistence(timeout: 12), "a paused omp share keeps its Chat tab")
        XCTAssertTrue(tab.isSelected, "Chat should be the guest's first tab")
        let chat = app.descendants(matching: .any)["chat-view"].firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 8))
        XCTAssertTrue(poll(8, every: 0.3) { self.turns(chat) > 0 },
                      "a paused agent's chat should load its turns (turns=\(turns(chat)))")
        XCTAssertFalse(app.descendants(matching: .any)["chat-loading"].exists, "no endless spinner")
        XCTAssertTrue(app.descendants(matching: .any)["chat-ask-waiting"].waitForExistence(timeout: 8),
                      "the conversation's question shows read-only")
        attach(app, "chat-guest-paused")
    }

    /// A host that predates guest transcripts: no Chat tab, the terminal as before.
    func testGuestHasNoChatTabOnAnOlderHost() {
        let app = launch("guestpane")
        XCTAssertTrue(app.otherElements["guest-terminal"].waitForExistence(timeout: 12))
        XCTAssertFalse(app.buttons["guest-tab-chat"].exists, "no capability, no Chat tab")
        XCTAssertFalse(app.descendants(matching: .any)["chat-view"].firstMatch.exists)
    }

    // MARK: - Screenshots

    /// The mockups' four screens (iPhone/iPad × own/shared), for the visual comparison.
    /// Not still, so the iPad sidebar shows keephair working as in the mockup; the guest's
    /// host also offers Gram (its tab and unread badge are in the mockup).
    func testScreenshotOwnChat() {
        let app = launch("chatview", still: false)
        openAgent("herdr-app", in: app)
        XCTAssertTrue(app.descendants(matching: .any)["chat-ask"].waitForExistence(timeout: 10))
        sleep(2)
        attach(app, "shot-own")
    }

    func testScreenshotSharedChat() {
        let app = launch("guestchat", ["HERDR_MOCK_GUEST_FEATURES": "gram"], still: false)
        XCTAssertTrue(app.descendants(matching: .any)["chat-ask-waiting"].waitForExistence(timeout: 15))
        sleep(2)
        attach(app, "shot-guest")
    }
}
