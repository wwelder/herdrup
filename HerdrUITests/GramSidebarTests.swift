import XCTest

/// On a wide window (iPad, and the Mac build, which uses the same split layout) Gram's sidebar
/// column lists the orchestrators, so it stays like every other section's; the rail stays the
/// owner's choice.
final class GramSidebarTests: XCTestCase {
    func testGramKeepsTheSidebarColumn() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("Exercises the split layout")
        }
        let app = XCUIApplication()
        app.launchEnvironment["HERDR_SCREENSHOT_MOCK"] = "list"
        // The simulator may remember a minimised sidebar from another test.
        app.launchArguments += ["-ui.sidebarMinimized", "NO"]
        app.launch()
        let minimise = app.buttons["Minimise sidebar"].firstMatch
        XCTAssertTrue(minimise.waitForExistence(timeout: 15), "the home opens with its sidebar")

        app.buttons["Gram"].firstMatch.tap()
        XCTAssertTrue(app.descendants(matching: .any)["gram-orchestrators"].waitForExistence(timeout: 5),
                      "the column lists Gram's orchestrators")
        XCTAssertTrue(minimise.exists, "Gram keeps the column")
        XCTAssertFalse(app.buttons["Expand sidebar"].firstMatch.exists, "no rail")
        attach(app, "1-gram-with-sidebar")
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
        XCTAssertFalse(expand.exists, "and the rail is gone")
    }
}
