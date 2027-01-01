import XCTest

/// The system keyboard comes and goes by a double tap on the empty scene, never from two quick taps
/// on the apps menu, and a single tap while it is up says how to put it away.
final class KeyboardUITests: XCTestCase {
    @MainActor
    private func launch(_ actions: String) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment = ["AFTERGLOW_view": "1", "AFTERGLOW_actions": actions]
        app.launch()
        sleep(8)
        return app
    }

    /// Above the keyboard, in the middle, where the cursor is.
    @MainActor
    private func middle(_ app: XCUIApplication, y: Double = 0.4) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: y))
    }

    @MainActor
    func testQuickTapsOnTheAppsMenuDoNotOpenTheKeyboard() {
        let app = launch("wait 2; open home")
        middle(app, y: 0.5).doubleTap()
        XCTAssertFalse(app.keyboards.firstMatch.waitForExistence(timeout: 3))
    }

    @MainActor
    func testADoubleTapOnTheEmptySceneShowsAndHidesTheKeyboard() {
        let app = launch("wait 3; press win:home:close")
        let keyboard = app.keyboards.firstMatch
        let hint = app.staticTexts["KeyboardHint"]
        middle(app).doubleTap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "a double tap on the empty scene did not show the keyboard")
        XCTAssertFalse(hint.exists)
        sleep(1)
        middle(app, y: 0.25).tap()
        XCTAssertTrue(hint.waitForExistence(timeout: 3), "a single tap did not say how to hide the keyboard")
        XCTAssertLessThanOrEqual(hint.frame.maxY, keyboard.frame.minY + 1, "the hint covers the keys")
        sleep(1)
        middle(app, y: 0.25).doubleTap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5), "a double tap did not hide the keyboard")
    }
}
