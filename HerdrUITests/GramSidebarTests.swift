import XCTest

/// On a wide window (iPad, and the Mac build, which uses the same split layout) Gram's sidebar
/// column lists the orchestrators, so it stays like every other section's; the rail stays the
/// owner's choice.
final class GramSidebarTests: XCTestCase {
    func testGramKeepsTheSidebarColumnAndListsTheOrchestrators() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("Exercises the split layout")
        }
        let app = XCUIApplication()
        app.launchEnvironment["HERDR_SCREENSHOT_MOCK"] = "list"
        // A Gram machine (never reached: any readable file stands in for its key) and its list.
        app.launchEnvironment["HERDR_DEBUG_SEED_HOST"] = "ci-gram|ci|127.0.0.1:9|/etc/hosts"
        app.launchEnvironment["HERDR_DEBUG_GRAM_TABS"] = #"[{"name":"one"},{"name":"two"}]"#
        // The simulator may remember a minimised sidebar from another test.
        app.launchArguments += ["-ui.sidebarMinimized", "NO"]
        app.launch()
        let minimise = app.buttons["Minimise sidebar"].firstMatch
        XCTAssertTrue(minimise.waitForExistence(timeout: 15), "the home opens with its sidebar")

        app.buttons["Gram"].firstMatch.tap()
        let machine = app.buttons["gram-machine-ci-gram"].firstMatch
        if machine.waitForExistence(timeout: 5) { machine.tap() }
        let one = app.buttons["gram-row-one"].firstMatch, two = app.buttons["gram-row-two"].firstMatch
        XCTAssertTrue(one.waitForExistence(timeout: 10), "a row per orchestrator")
        XCTAssertTrue(two.exists)
        XCTAssertTrue(minimise.exists, "Gram keeps the column")
        XCTAssertFalse(app.buttons["gram-tab-one"].exists, "no pills beside the list")
        one.tap()   // an earlier run may have left "two" picked
        XCTAssertTrue(app.descendants(matching: .any)["gram-page-one"].waitForExistence(timeout: 5), "the first row's conversation")

        two.tap()
        XCTAssertTrue(app.descendants(matching: .any)["gram-page-two"].waitForExistence(timeout: 5), "the picked row's conversation")
        // The other page stays mounted (kept warm), out of reach.
        XCTAssertFalse(app.descendants(matching: .any)["gram-page-one"].isHittable, "in place of the other")
        XCTAssertTrue(two.isSelected)
        attach(app, "1-gram-sidebar-rows")

        // Hidden column: the pills pick the orchestrator instead.
        minimise.tap()
        XCTAssertTrue(app.buttons["gram-tab-one"].waitForExistence(timeout: 5), "pills while the column is hidden")
    }

    /// With the sidebar minimised as a preference, one tap on the chevron opens the column on
    /// Gram: the preference changing must not put Gram's rail straight back.
    func testTheChevronOpensTheColumnOnGramInOneTapWhenTheSidebarIsMinimised() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("Exercises the split layout")
        }
        let app = XCUIApplication()
        app.launchEnvironment["HERDR_SCREENSHOT_MOCK"] = "list"
        app.launchArguments += ["-ui.sidebarMinimized", "YES"]
        app.launch()
        let expand = app.buttons["Expand sidebar"].firstMatch
        XCTAssertTrue(expand.waitForExistence(timeout: 15), "the home opens on its rail")
        app.buttons["Gram"].firstMatch.tap()
        XCTAssertTrue(expand.waitForExistence(timeout: 5), "the rail stays on Gram")
        expand.tap()
        XCTAssertTrue(app.buttons["Minimise sidebar"].firstMatch.waitForExistence(timeout: 5),
                      "one tap opens the column")
        XCTAssertTrue(app.descendants(matching: .any)["gram-orchestrators"].waitForExistence(timeout: 5),
                      "and it is Gram's")
        XCTAssertFalse(expand.exists, "and the rail is gone")
    }
}
