import AfterglowPlus
import CoreGraphics
import ImageIO
import MediaPlayer
import Photos
import UIKit
import WebKit
import XCTest
@testable import Afterglow

/// The running app, driven from its own test script (`Renderer.play`, the steps of the `actions`
/// launch option): every window opened, its buttons pressed, every game played, a WebXR page
/// entered and the locks met, frame after frame of the real renderer. It passes when nothing
/// stops the app and each picture taken on the way has something in it.
@MainActor
class Tour: XCTestCase {
    fileprivate var renderer: Renderer!
    private static let gallery = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("gallery")

    override func setUp() async throws {
        renderer = try await Self.running()
        Plus.shared.pretend(true)
        try await play(["end", "look 0 0"] + WindowKind.allCases.map { "press win:\($0.rawValue):close" })
    }

    override func tearDown() async throws {
        renderer?.lock?.removePasscode()
        renderer?.play(["end", "fakehand off", "look 0 0"] + WindowKind.allCases.map { "press win:\($0.rawValue):close" })
        try await Task.sleep(for: .milliseconds(600))
        Plus.shared.pretend(nil)
    }

    /// The renderer the app's own screen made.
    private static func running() async throws -> Renderer {
        for _ in 0..<100 {
            for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
                for window in scene.windows {
                    var views: [UIView] = [window]
                    while let view = views.popLast() {
                        if let metal = view as? MetalLayerView, let renderer = metal.model?.renderer { return renderer }
                        views += view.subviews
                    }
                }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw XCTSkip("The app's screen is not up in this test host")
    }

    fileprivate func play(_ steps: [String], file: StaticString = #filePath, line: UInt = #line) async throws {
        renderer.play(steps)
        let before = renderer.scriptState.frames
        let waits = steps.filter { $0.hasPrefix("wait ") }.compactMap { Double($0.dropFirst(5)) }.reduce(0, +)
        let end = Date().addingTimeInterval(waits * 2 + Double(steps.count) + 20)
        while !renderer.scriptDone {
            guard Date() < end else { XCTFail("the script did not finish: \(renderer.scriptState.frames - before) frames drawn, last step \(renderer.scriptState.step)", file: file, line: line); return }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Takes a picture of the left eye and says whether it is more than one flat colour.
    fileprivate func picture(_ name: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        let url = Self.gallery.appendingPathComponent(name + ".png")
        try? FileManager.default.removeItem(at: url)
        try await play(["shot \(name)"])
        var image: CGImage?
        for _ in 0..<100 where image == nil {
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetStatus(source) == .statusComplete { image = CGImageSourceCreateImageAtIndex(source, 0, nil) }
            if image == nil { try await Task.sleep(for: .milliseconds(100)) }
        }
        let taken = try XCTUnwrap(image, "no picture of \(name)", file: file, line: line)
        let context = try XCTUnwrap(CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 64, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(taken, in: CGRect(x: 0, y: 0, width: 64, height: 64))
        let pixels = [UInt8](UnsafeRawBufferPointer(start: try XCTUnwrap(context.data), count: 64 * 64))
        let mean = pixels.reduce(0) { $0 + Double($1) } / Double(pixels.count)
        let spread = (pixels.reduce(0) { $0 + (Double($1) - mean) * (Double($1) - mean) } / Double(pixels.count)).squareRoot()
        XCTAssertGreaterThan(spread, 2, "\(name) is one flat colour", file: file, line: line)
    }

    fileprivate func isOpen(_ kind: WindowKind) -> Bool { renderer.windows?.window(kind) != nil }
}

/// The windows, the browser with a WebXR session, the locks and the plans.
@MainActor
final class TourTests: Tour {
    // MARK: Windows

    func testHomeAndTheDock() async throws {
        try await play(["open home", "wait 1", "dock", "look 0 -24", "wait 1"])
        try await picture("tour-dock")
        try await play(["press toggle:hands", "wait 0.2", "press toggle:hands", "press toggle:surfaces", "fakeplanes", "wait 1", "press toggle:occlusion", "press toggle:occlusion",
                        "look 0 0", "wait 1", "press win:home:move", "look 20 5", "wait 0.5", "press win:home:move", "press win:home:larger", "wait 0.3",
                        "press win:home:minimize", "wait 0.5", "press win:home", "wait 0.5"])
        XCTAssertEqual(renderer.windows?.window(.home)?.minimized, false)
        try await play(["press toggle:surfaces", "press recentre", "wait 0.3"])
    }

    func testSettings() async throws {
        let settings = Settings.shared
        let before = (settings.renderScalePercent, settings.targetFrameRate, settings.textScaleLive, settings.handHzLive, settings.extraPredictionMs)
        try await play(["open settings", "wait 1"])
        try await picture("tour-settings")
        for id in ["renderScale", "fps", "textScale", "handHz", "prediction"] { try await play(["press minus:\(id)", "wait 0.1", "press plus:\(id)", "wait 0.1"]) }
        (settings.renderScalePercent, settings.targetFrameRate, settings.textScaleLive, settings.handHzLive, settings.extraPredictionMs) = before
        // Every switch but the passcode's, on and off again.
        let toggles = try XCTUnwrap(renderer.settingsWindow).panel.buttons.map(\.id).filter { $0.hasPrefix("toggle:") && $0 != "toggle:passcode" && $0 != "toggle:tracker" }
        XCTAssertGreaterThan(toggles.count, 2)
        for id in toggles { try await play(["press \(id)", "wait 0.4", "press \(id)", "wait 0.2"]) }
        XCTAssertTrue(isOpen(.settings))
    }

    func testThePasscode() async throws {
        let lock = try XCTUnwrap(renderer.lock)
        func keys(_ code: String) -> [String] { code.map { "press key:\($0)" } }
        try await play(["open settings", "wait 0.5", "press toggle:passcode", "wait 0.5"])
        XCTAssertTrue(lock.locked)
        try await play(keys("123456") + keys("654321") + keys("123456") + keys("123456") + ["wait 0.3"])
        XCTAssertFalse(lock.locked)
        try XCTSkipUnless(lock.isSet, "this test host has no keychain")
        try await play(["lock", "wait 0.5"])
        XCTAssertTrue(lock.locked)
        try await picture("tour-lock")
        try await play(keys("11") + ["press key:⌫", "press key:⌫"] + keys("111111") + ["wait 0.2"])
        XCTAssertTrue(lock.locked, "a wrong passcode opened it")
        try await play(keys("123456") + ["wait 0.3"])
        XCTAssertFalse(lock.locked)
        try await play(["press toggle:passcode", "wait 0.3"])
        XCTAssertFalse(lock.isSet)
    }

    func testPlaces() async throws {
        try await play(["open places", "wait 1.5"])
        try await picture("tour-places")
        let places = try XCTUnwrap(renderer.places)
        let was = places.choice
        for id in ["nextpage", "prevpage", "night", "night", "rescan", "synth"] { try await play(["press \(id)", "wait 0.4"]) }
        for world in 1...3 { try await play(["world \(world)", "wait 1.5"]) }
        try await picture("tour-world")
        XCTAssertNotEqual(places.choice, .synthwave)
        try await play(["press synth", "wait 0.3"])
        XCTAssertEqual(places.choice, .synthwave)
        if was == .room { try await play(["press room"]) }
    }

    /// The Files window with three of the app's own photospheres and a video made here.
    func testFiles() async throws {
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Media")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let names = ["mountain-lake-dawn.jpg", "forest-cabin-night.jpg", "space-station.jpg"]
        var added: [URL] = []
        for name in names {
            let from = try XCTUnwrap(Bundle.main.url(forResource: name, withExtension: nil, subdirectory: "Places")), to = folder.appendingPathComponent("tour-" + name)
            try? FileManager.default.removeItem(at: to)
            try FileManager.default.copyItem(at: from, to: to)
            added.append(to)
        }
        defer { for file in added { try? FileManager.default.removeItem(at: file) } }
        try await play(["open files", "wait 2", "press album:0", "wait 2.5"])
        try await picture("tour-files")
        let media = try XCTUnwrap(renderer.media)
        try await play(["press down", "press up", "press item:0", "wait 2.5"])
        XCTAssertEqual(media.screen, .viewing)
        try await picture("tour-photo")
        for id in ["yawL", "yawR", "recentre", "nextItem", "prevItem", "format"] { try await play(["press \(id)", "wait 0.6"]) }
        let formats = media.controls.buttons.map(\.id).filter { $0.hasPrefix("fmt:") }
        XCTAssertGreaterThan(formats.count, 4)
        for id in formats { try await play(["press \(id)", "wait 0.4"]); if !media.controls.buttons.contains(where: { $0.id.hasPrefix("fmt:") }) { try await play(["press format", "wait 0.2"]) } }
        try await play(["press fmtclose", "press hide", "wait 0.4", "tap", "wait 0.4", "press exit", "wait 0.5", "type forest", "wait 0.5", "press back", "wait 0.5"])
        XCTAssertTrue(isOpen(.files))
    }

    /// Opened only where the simulator lets it: with no permission the first look at the library asks for it.
    func testMusicAndMedia() async throws {
        if MPMediaLibrary.authorizationStatus() != .notDetermined { try await play(["open music", "wait 1", "press library", "wait 0.3", "press next", "press prev", "press nowplaying", "wait 0.3"]) }
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) != .notDetermined { try await play(["open media", "wait 2", "press down", "press up", "press album:0", "wait 2", "press item:0", "wait 2", "press exit", "wait 0.5"]) }
        try await play(["wait 0.2"])
    }

    // MARK: The browser and WebXR

    /// The fixture page of the WebXR layer's own tests, as if it came from a site.
    private func openScene(_ site: String) async throws -> WKWebView {
        if renderer.browser == nil { try await play(["open browser", "wait 1.5"]) }
        let view = try XCTUnwrap(renderer.browser?.current?.webView)
        let html = try String(contentsOf: XCTUnwrap(Bundle(for: Self.self).url(forResource: "scene", withExtension: "html")), encoding: .utf8)
        let address = try XCTUnwrap(URL(string: site))
        // A busy machine can drop a load that comes while WebKit is still starting; it is asked again.
        for _ in 0..<6 {
            view.loadHTMLString(html, baseURL: address)
            let up = try await wait(12) { await self.number("window.pageLog && location.href === '\(address.absoluteString)' ? 1 : 0", in: view) == 1 }
            if up { return view }
        }
        let state = await number("['loading','interactive','complete'].indexOf(document.readyState)", in: view)
        throw Stuck.page("\(site) is not up: the view is at \(view.url?.absoluteString ?? "nothing"), loading \(view.isLoading), document \(state)")
    }
    private enum Stuck: Error { case page(String) }
    @MainActor private final class Once {
        private var done: CheckedContinuation<Double, Never>?
        init(_ done: CheckedContinuation<Double, Never>) { self.done = done }
        func answer(_ value: Double) { done?.resume(returning: value); done = nil }
    }
    /// A page's answer as a number; -1 when it has none, or gives none within five seconds.
    private func number(_ script: String, in view: WKWebView) async -> Double {
        await withCheckedContinuation { (done: CheckedContinuation<Double, Never>) in
            let once = Once(done)
            view.evaluateJavaScript(script) { value, _ in once.answer((value as? NSNumber)?.doubleValue ?? -1) }
            Task { @MainActor in try? await Task.sleep(for: .seconds(5)); once.answer(-1) }
        }
    }
    /// Presses the page's Enter VR button, and answers the question about the hands once its buttons are up.
    private func enter() async throws {
        try await play(["immersive"])
        let end = Date().addingTimeInterval(20)
        while Date() < end {
            guard let browser = renderer.browser else { break }
            if browser.isImmersive { return }
            if browser.prompt != nil { try await play(["wait 0.3", "press yes", "wait 0.2"]) } else { try await Task.sleep(for: .milliseconds(100)) }
        }
        let view = renderer.browser?.current?.webView
        var page = "no page"
        if let view { page = "\(view.url?.absoluteString ?? "nothing"), loading \(view.isLoading), refused \(await number("pageLog.refused ? 1 : 0", in: view)), frames \(await number("pageLog.frames", in: view))" }
        throw Stuck.page("no session: \(page); question \(renderer.browser?.prompt.map { "\($0)" } ?? "none"), Plus's window \(isOpen(.plus)), held \(Plus.shared.heldExperiences.map(\.id))")
    }
    private func wait(_ seconds: Double = 12, for what: () async -> Bool) async throws -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { if await what() { return true }; try await Task.sleep(for: .milliseconds(100)) }
        return false
    }

    func testABrowserSession() async throws {
        let view = try await openScene("https://one.example/")
        try await picture("tour-browser")
        try await play(["press new", "wait 0.5", "press close", "wait 0.5", "look 10 5", "wait 0.3", "look 0 0"])
        try await enter()
        let drawing = try await wait { await self.number("pageLog.frames", in: view) > 20 }
        XCTAssertTrue(drawing, "the page is not drawing")
        try await play(["look 90 0", "wait 1", "tap", "wait 0.5"])
        let turned = await number("pageLog.views[0].projection.length", in: view)
        XCTAssertEqual(turned, 16)
        let state = await number("pageLog.state && pageLog.state.program && pageLog.state.buffer && pageLog.state.texture ? 1 : 0", in: view)
        XCTAssertEqual(state, 1, "the app changed the page's drawing state")
        try await play(["end"])
        let left = try await wait { self.renderer.browser?.isImmersive == false }
        XCTAssertTrue(left)
        let told = try await wait { await self.number("pageLog.events.indexOf('end') >= 0 ? 1 : 0", in: view) == 1 }
        XCTAssertTrue(told, "the page was not told that the session ended")
    }

    /// The fourth experience of the week, end to end: refused without a crash, the headset's window
    /// says why, nothing is sold there, and swapping one out lets it start.
    func testTheFourthExperienceMeetsTheLock() async throws {
        Plus.shared.pretend(false)
        for site in ["one", "two", "three"] {
            _ = try await openScene("https://\(site).example/")
            try await enter()
            try await play(["wait 0.5", "end"])
            _ = try await wait { self.renderer.browser?.isImmersive == false }
        }
        XCTAssertEqual(Set(Plus.shared.heldExperiences.map(\.id)), ["one.example", "two.example", "three.example"])
        let view = try await openScene("https://four.example/")
        try await play(["immersive"])
        let shown = try await wait { self.isOpen(.plus) }
        XCTAssertTrue(shown, "the headset's window did not open")
        XCTAssertFalse(renderer.browser?.isImmersive ?? true)
        let refused = try await wait { await self.number("pageLog.refused ? 1 : 0", in: view) == 1 }
        XCTAssertTrue(refused, "the page was left waiting")
        try await play(["wait 0.5"])
        try await picture("tour-lock-experiences")
        XCTAssertEqual(renderer.plusWindow?.page, .experiences)
        try await play(["press swap:0", "wait 0.5"])
        try await enter()
        XCTAssertFalse(Plus.shared.plansShown, "the plans interrupted the viewer")
    }

    /// Each lock met inside the viewer opens the same window and changes nothing else.
    func testTheLocksInTheViewer() async throws {
        Plus.shared.pretend(false)
        try await play(["open files", "wait 0.6"])
        XCTAssertTrue(isOpen(.plus))
        XCTAssertFalse(isOpen(.files))
        try await picture("tour-lock-files")
        try await play(["press win:plus:close", "open settings", "wait 0.5", "press toggle:passcode", "wait 0.5"])
        XCTAssertTrue(isOpen(.plus))
        XCTAssertFalse(renderer.lock?.locked ?? true)
        try await play(["press win:plus:close", "press toggle:tracker", "wait 0.5"])
        XCTAssertTrue(isOpen(.plus))
        XCTAssertFalse(Settings.shared.ownTracker)
        XCTAssertFalse(Plus.shared.plansShown)
    }

    // MARK: The phone's own screen

    func testThePlansOpenOnThePhone() async throws {
        Plus.shared.pretend(false)
        Plus.shared.openPlans(about: .filesPlayer)
        try await Task.sleep(for: .seconds(2))
        XCTAssertTrue(Plus.shared.plansShown)
        let root = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow?.rootViewController }.first
        XCTAssertNotNil(root?.presentedViewController, "the plans' screen is not up")
        Plus.shared.plansShown = false
        try await Task.sleep(for: .seconds(1))
    }
}

/// Every game, played for a while with a hand, a gaze and each of its buttons.
@MainActor
final class TourGamesTests: Tour {
    private func start(_ game: Int) async throws {
        try await play(["open games", "wait 0.4", "press game:\(game)", "wait 1"])
        XCTAssertNotNil(renderer.games?.current)
    }
    /// Every control of the running game, once.
    private func pressControls() async throws {
        let ids = try XCTUnwrap(renderer.games).controlsPanel.buttons.map(\.id).filter { $0 != "stop" && $0 != "music" }
        for id in ids { try await play(["press \(id)", "wait 0.25"]) }
    }
    private func hands(_ sweep: [(Int, Int)]) -> [String] {
        ["fakehand 1"] + sweep.flatMap { ["look \($0.0) \($0.1)", "wait 0.2"] } + ["fakehand 0", "wait 0.2", "fakehand punch", "wait 0.3", "fakehand 1", "tap", "wait 0.2", "fakehand off"]
    }
    private let sweep = [(-20, -14), (-8, -4), (4, -14), (16, -6), (0, -30), (0, -8)]

    func testPaintBlobsVacuumAndToys() async throws {
        for game in 0...3 {
            try await start(game)
            try await play(hands(sweep))
            try await pressControls()
            try await play(hands(sweep.reversed()))
            try await picture("tour-game-\(game)")
        }
    }

    func testGolfRideAndPortal() async throws {
        for game in 4...6 {
            try await start(game)
            try await play(hands(sweep))
            try await pressControls()
            try await play(["wait 4"] + hands(sweep))
            try await picture("tour-game-\(game)")
        }
        try await play(["press portal:through", "wait 1.5", "press reset", "wait 0.5"])
    }

    func testRhythmTowerAndGarden() async throws {
        for game in 7...9 {
            try await start(game)
            try await play(hands(sweep))
            try await pressControls()
            if game == 8 {
                // Drops until one misses: the summary, and again.
                try await play(["tower 6", "look 0 -24", "wait 0.5"] + (0..<18).flatMap { _ in ["tap", "wait 0.41"] })
                if renderer.games?.current?.summary != nil { try await play(["press again", "wait 0.5"]) }
            } else { try await play(["wait 4"] + hands(sweep)) }
            try await picture("tour-game-\(game)")
        }
    }

    func testPongAndDrive() async throws {
        for game in 10...11 {
            try await start(game)
            try await play(hands(sweep))
            try await pressControls()
            try await play(["wait 5"] + hands(sweep))
            try await picture("tour-game-\(game)")
        }
        try await play(["press stop", "wait 0.4"])
        XCTAssertNil(renderer.games?.current)
    }
}
