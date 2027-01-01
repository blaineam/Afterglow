import XCTest

/// The system keyboard never comes up over the scene: once it did, there was no way to put it away.
final class KeyboardUITests: XCTestCase {
    @MainActor
    func testDoubleTapsRaiseNoSystemKeyboard() {
        let app = XCUIApplication()
        app.launchEnvironment = ["AFTERGLOW_view": "1", "AFTERGLOW_actions": "wait 2; open home"]
        app.launch()
        sleep(6)
        // On the apps menu, which opens ahead, then on empty scene off to each side of it.
        for (x, y) in [(0.5, 0.5), (0.08, 0.5), (0.5, 0.92)] {
            app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)).doubleTap()
            XCTAssertFalse(app.keyboards.firstMatch.waitForExistence(timeout: 3), "a double tap at \(x), \(y) raised the system keyboard")
        }
    }
}
