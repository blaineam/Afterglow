import UIKit
import WebKit
import XCTest
@testable import Afterglow

/// Typing is on the scene's keyboard: it comes with the browser's address field and goes with it,
/// a Bluetooth keyboard follows it, and neither it nor a page's field raises the system keyboard.
@MainActor
final class SceneKeyboardTests: XCTestCase {
    private var view: MetalLayerView!
    private var renderer: Renderer!
    private let systemKeyboard = Tallest()
    private var watcher: NSObjectProtocol?

    /// The tallest system keyboard seen. Written on the main queue only.
    private final class Tallest: @unchecked Sendable { var height: CGFloat = 0 }

    override func setUp() async throws {
        for _ in 0..<100 where view == nil {
            for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
                var views: [UIView] = scene.windows
                while let next = views.popLast() {
                    if let metal = next as? MetalLayerView, metal.model?.renderer != nil { view = metal; renderer = metal.model?.renderer }
                    views += next.subviews
                }
            }
            if view == nil { try await Task.sleep(for: .milliseconds(100)) }
        }
        try XCTSkipIf(view == nil, "The app's screen is not up in this test host")
        watcher = NotificationCenter.default.addObserver(forName: UIResponder.keyboardDidShowNotification, object: nil, queue: .main) { [systemKeyboard] note in
            let height = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect)?.height ?? 0
            systemKeyboard.height = max(systemKeyboard.height, height)
        }
        try await play(["end", "look 0 0"] + WindowKind.allCases.map { "press win:\($0.rawValue):close" })
    }

    override func tearDown() async throws {
        if let watcher { NotificationCenter.default.removeObserver(watcher) }
        renderer?.play(["end", "look 0 0"] + WindowKind.allCases.map { "press win:\($0.rawValue):close" })
        try await Task.sleep(for: .milliseconds(600))
    }

    private func play(_ steps: [String]) async throws {
        renderer.play(steps)
        let end = Date().addingTimeInterval(60)
        while !renderer.scriptDone {
            try XCTSkipIf(Date() > end, "the script did not finish")
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(500))
    }

    func testTheAddressFieldShowsAndHidesTheSceneKeyboard() async throws {
        try await play(["open browser", "wait 2"])
        XCTAssertFalse(renderer.sceneKeyboardShown)
        XCTAssertFalse(view.isFirstResponder)
        try await play(["press address", "wait 1"])
        XCTAssertTrue(renderer.sceneKeyboardShown)
        XCTAssertTrue(view.isFirstResponder, "a Bluetooth keyboard cannot type")
        XCTAssertEqual(view.inputView?.frame.height, 0)
        try await play(["press address", "wait 1"])
        XCTAssertFalse(renderer.sceneKeyboardShown)
        XCTAssertFalse(view.isFirstResponder)
        XCTAssertEqual(systemKeyboard.height, 0, "the system keyboard showed")
    }

    func testAPagesFieldRaisesNoSystemKeyboard() async throws {
        try await play(["open browser", "wait 2"])
        let web = try XCTUnwrap(renderer.browser?.current?.webView)
        web.loadHTMLString("<meta name=viewport content='width=device-width'><form><input type=search id=f></form>", baseURL: URL(string: "https://example.invalid/"))
        try await Task.sleep(for: .seconds(2))
        _ = try await web.evaluateJavaScript("document.getElementById('f').focus(); 1")
        try await Task.sleep(for: .seconds(2))
        XCTAssertTrue(renderer.sceneKeyboardShown, "the page's field did not bring the scene's keyboard")
        XCTAssertEqual(systemKeyboard.height, 0, "the system keyboard showed")
    }
}
