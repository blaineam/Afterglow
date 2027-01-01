import Metal
import WebKit
import XCTest
@testable import Afterglow

/// The browser's pure parts: address normalisation, shortening, the store's rules, the bridge's
/// string escaping and config.
final class BrowserTests: XCTestCase {
    /// Pages that show VR only to a headset's browser are asked for as one, and no others.
    @MainActor func testAPageMayAskForAHeadsetsBrowser() async throws {
        let configuration = WebTab.configuration(private: true, userScripts: [], handler: nil, handlerNames: [])
        let tab = WebTab(device: try XCTUnwrap(MTLCreateSystemDefaultDevice()), isPrivate: true, configuration: configuration, pageSize: CGSize(width: 320, height: 200))
        tab.wantsHeadset = { $0.host == "headset.example" }
        for (host, agent) in [("headset.example", WebTab.headsetAgent), ("plain.example", WebTab.phoneAgent)] {
            tab.webView.loadHTMLString("<p>page</p>", baseURL: URL(string: "https://\(host)/"))
            for _ in 0..<50 where tab.webView.customUserAgent != agent { try await Task.sleep(for: .milliseconds(100)) }
            XCTAssertEqual(tab.webView.customUserAgent, agent, host)
        }
        tab.webView.stopLoading()
    }

    func testNormalizeAddress() {
        XCTAssertEqual(WebBridge.normalizeAddress("https://example.com/a"), "https://example.com/a")
        XCTAssertEqual(WebBridge.normalizeAddress("example.com"), "https://example.com")
        XCTAssertEqual(WebBridge.normalizeAddress("localhost:8080"), "https://localhost:8080")
        XCTAssertEqual(WebBridge.normalizeAddress("three.js cubes"), "https://duckduckgo.com/?q=three.js%20cubes")
        XCTAssertEqual(WebBridge.normalizeAddress("  "), "")
        XCTAssertEqual(WebBridge.normalizeAddress("afterglow://start"), "afterglow://start")
    }

    /// A login offer's host comes from the frame's real URL, in the Keychain's `location.host` form.
    func testLoginHostIsTheRealOrigin() {
        XCTAssertEqual(Browser.loginHost(of: URL(string: "https://Example.com/login")), "example.com")
        XCTAssertEqual(Browser.loginHost(of: URL(string: "https://example.com:443/")), "example.com")
        XCTAssertEqual(Browser.loginHost(of: URL(string: "http://localhost:8080/")), "localhost:8080")
        XCTAssertNil(Browser.loginHost(of: URL(string: "file:///tmp/a.html")))
        XCTAssertNil(Browser.loginHost(of: URL(string: "afterglow://start")))
        XCTAssertNil(Browser.loginHost(of: nil))
    }

    @MainActor func testClearingWebsiteDataSignsOutEverywhere() async throws {
        let cookie = try XCTUnwrap(HTTPCookie(properties: [.name: "session", .value: "1", .domain: "site.example", .path: "/", .expires: Date().addingTimeInterval(3600)]))
        let pages = WKWebsiteDataStore.default().httpCookieStore
        await pages.setCookie(cookie)
        HTTPCookieStorage.shared.setCookie(cookie)
        await Browser.clearWebsiteData()
        let left = await pages.allCookies()
        XCTAssertFalse(left.contains { $0.domain == "site.example" })
        XCTAssertFalse((HTTPCookieStorage.shared.cookies ?? []).contains { $0.domain == "site.example" })
    }

    /// The start page's button reaches the app.
    @MainActor func testTheStartPageAsksForWebsiteDataToBeCleared() async throws {
        final class Heard: NSObject, WKScriptMessageHandler {
            var events: [String] = []
            func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
                if let event = (message.body as? [String: Any])?["event"] as? String { events.append(event) }
            }
        }
        let heard = Heard(), configuration = WKWebViewConfiguration()
        configuration.userContentController.add(heard, name: "afterglow")
        let page = try XCTUnwrap(WebBridge.startPage)
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 800), configuration: configuration)
        web.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        for _ in 0..<100 where !heard.events.contains("startpage") { try await Task.sleep(for: .milliseconds(100)) }
        _ = try await web.evaluateJavaScript("document.getElementById('cleardata').click();0")
        for _ in 0..<50 where !heard.events.contains("clearwebsitedata") { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(heard.events.contains("clearwebsitedata"))
    }

    func testShorten() {
        XCTAssertEqual(WebBridge.shorten("https://www.example.com/"), "example.com")
        XCTAssertEqual(WebBridge.shorten("afterglow://start"), "Start")
        XCTAssertTrue(WebBridge.shorten("https://example.com/a/very/long/path/that/goes/on/and/on").hasSuffix("…"))
    }

    func testJsStringEscapes() {
        XCTAssertEqual(WebBridge.jsString("plain"), "\"plain\"")
        XCTAssertEqual(WebBridge.jsString("a\"b\\c"), "\"a\\\"b\\\\c\"")
        XCTAssertFalse(WebBridge.jsString("x\u{2028}y").contains("\u{2028}"))
    }

    func testConfigJsonCarriesTheViewer() {
        let config = WebBridge.Config(screenMeters: SIMD2(0.1584, 0.0729), screenToLens: 0.0393, interLens: 0.0639, yEyeOffset: 0.03645,
                                      k: [0.3358, 0.5535], fov: [SIMD4(1.0472, 0.8727, 1.0053, 1.0053), SIMD4(0.8727, 1.0472, 1.0053, 1.0053)],
                                      hasPosition: true, screenPixels: SIMD2(2868, 1320), renderScale: 100)
        let json = config.json
        let data = try! JSONSerialization.jsonObject(with: json.data(using: .utf8)!) as! [String: Any]
        XCTAssertEqual((data["screen"] as! [Double])[0], 0.1584, accuracy: 1e-6)
        XCTAssertEqual((data["k"] as! [Double]).count, 2)
        XCTAssertEqual((data["fov"] as! [[Double]]).count, 2)
        XCTAssertEqual(data["hasPosition"] as! Bool, true)
        XCTAssertEqual((data["screenPixels"] as! [Int])[0], 2868)
        XCTAssertEqual(data["mono"] as! Bool, false)
    }

    func testHistoryAndBookmarks() {
        var state = BrowserState()
        BrowserStore.visited(BrowserRecord(url: "https://a.com", title: "A"), in: &state)
        BrowserStore.visited(BrowserRecord(url: "https://b.com", title: "B"), in: &state)
        BrowserStore.visited(BrowserRecord(url: "https://a.com", title: "A again"), in: &state)
        XCTAssertEqual(state.history.map(\.url), ["https://a.com", "https://b.com"])
        XCTAssertEqual(state.history.first?.title, "A again")
        XCTAssertTrue(BrowserStore.toggleBookmark(BrowserRecord(url: "https://a.com", title: "A"), in: &state))
        XCTAssertEqual(state.bookmarks.count, 1)
        XCTAssertFalse(BrowserStore.toggleBookmark(BrowserRecord(url: "https://a.com", title: "A"), in: &state))
        XCTAssertEqual(state.bookmarks.count, 0)
    }

    func testHeadsetTapTiming() {
        let detector = HeadsetTapDetector()
        // Fed with made-up motion: a spike, quiet, a spike within the window is a double tap.
        func sample(_ g: Double, at t: Double) -> Int {
            let motion = FakeMotion(magnitude: g, time: t)
            return detector.feed(magnitude: Float(motion.magnitude), time: motion.time)
        }
        XCTAssertEqual(sample(0.1, at: 0), 0)
        XCTAssertEqual(sample(1.5, at: 0.1), 1)
        XCTAssertEqual(sample(1.5, at: 0.15), 0)     // the same tap's ringing
        XCTAssertEqual(sample(1.5, at: 0.4), 2)      // the second tap
        XCTAssertEqual(sample(1.5, at: 2.0), 1)      // too late to pair: a new first
    }

    struct FakeMotion { var magnitude: Double; var time: Double }

    /// A site's say over the hands is its own, and the button cycles ask, always, never.
    func testHandAccessPerSite() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "afterglow.test.handaccess"))
        defaults.removePersistentDomain(forName: "afterglow.test.handaccess")
        XCTAssertEqual(HandAccess.policy(for: "a.example", in: defaults), .ask)
        HandAccess.set(.always, for: "a.example", in: defaults)
        XCTAssertEqual(HandAccess.policy(for: "a.example", in: defaults), .always)
        XCTAssertEqual(HandAccess.policy(for: "b.example", in: defaults), .ask, "one site's answer is not another's")
        XCTAssertEqual(HandAccess.ask.next, .always)
        XCTAssertEqual(HandAccess.always.next, .never)
        XCTAssertEqual(HandAccess.never.next, .ask)
        HandAccess.set(.ask, for: "a.example", in: defaults)
        XCTAssertEqual(HandAccess.policy(for: "a.example", in: defaults), .ask)
        defaults.removePersistentDomain(forName: "afterglow.test.handaccess")
    }

    /// A correction goes in at the cursor, and what comes after it stays (owner, 2026-11-08).
    func testTextEditCorrectsInPlace() {
        var edit = TextEdit("helo world")
        XCTAssertEqual(edit.caret, 10)
        for _ in 0..<7 { edit.left() }
        XCTAssertEqual(edit.before, "hel")
        edit.insert("l")
        XCTAssertEqual(edit.text, "hello world")
        XCTAssertEqual(edit.before, "hell")
        edit.backspace()
        XCTAssertEqual(edit.text, "helo world")
        edit.right()
        XCTAssertEqual(edit.before, "helo")
        for _ in 0..<20 { edit.right() }
        XCTAssertEqual(edit.caret, 10)
        for _ in 0..<20 { edit.left() }
        XCTAssertEqual(edit.caret, 0)
        edit.backspace()
        XCTAssertEqual(edit.text, "helo world", "nothing before the start to delete")
        var emoji = TextEdit("a😀b")
        emoji.left(); emoji.left()
        XCTAssertEqual(emoji.before, "a", "an emoji is one step")
        XCTAssertFalse(emoji.key("Enter"))
        emoji.key("Clear")
        XCTAssertEqual(emoji, TextEdit())
    }

    /// The bar shows the part round the cursor and says where it runs on.
    @MainActor func testKeyboardBarLine() {
        XCTAssertEqual(KeyboardPanel.fieldLine(before: "", after: ""), "▏")
        XCTAssertEqual(KeyboardPanel.fieldLine(before: "hel", after: "lo"), "hel▏lo")
        let long = String(repeating: "a", count: 100)
        let line = KeyboardPanel.fieldLine(before: long, after: long, fits: 40)
        XCTAssertTrue(line.hasPrefix("…"))
        XCTAssertTrue(line.hasSuffix("…"))
        XCTAssertTrue(line.contains("▏"))
        XCTAssertLessThanOrEqual(line.count, 43)
        XCTAssertTrue(KeyboardPanel.fieldLine(before: long, after: "", fits: 40).hasSuffix("▏"))
    }

    /// The app's check of its own snapshot against what the page says its video mirror shows.
    func testMirrorVerdict() {
        XCTAssertEqual(Browser.mirrorVerdict(pageMean: 90, share: 1, snapshotMax: 140, path: "canvas"), .inSnapshot)
        XCTAssertEqual(Browser.mirrorVerdict(pageMean: 90, share: 1, snapshotMax: 3, path: "canvas"), .canvasMissing)
        XCTAssertEqual(Browser.mirrorVerdict(pageMean: 90, share: 1, snapshotMax: 3, path: "image"), .imageMissing)
        XCTAssertEqual(Browser.mirrorVerdict(pageMean: 90, share: 1, snapshotMax: 140, path: "image"), .inSnapshot)
        // A dark frame, a video mostly out of view, or no snapshot: nothing is concluded.
        XCTAssertEqual(Browser.mirrorVerdict(pageMean: 12, share: 1, snapshotMax: 3, path: "canvas"), .inconclusive)
        XCTAssertEqual(Browser.mirrorVerdict(pageMean: 90, share: 0.2, snapshotMax: 3, path: "canvas"), .inconclusive)
        XCTAssertEqual(Browser.mirrorVerdict(pageMean: 90, share: 1, snapshotMax: nil, path: "canvas"), .inconclusive)
        // Something solid of the page's over the video's middle: the snapshot shows that, not the mirror.
        XCTAssertEqual(Browser.mirrorVerdict(pageMean: 90, share: 1, snapshotMax: 3, path: "canvas", covered: true), .inconclusive)
    }

    /// A page's "share in view" is any script's to write; NaN, infinity and 1e300 trapped in Int().
    func testMirrorShareFromAPageIsBounded() {
        XCTAssertEqual(Browser.unitShare(NSNumber(value: 0.75)), 0.75)
        XCTAssertEqual(Browser.unitShare(NSNumber(value: 1e300)), 1)
        XCTAssertEqual(Browser.unitShare(NSNumber(value: -1e300)), 0)
        XCTAssertEqual(Browser.unitShare(NSNumber(value: Double.infinity)), 0)
        XCTAssertEqual(Browser.unitShare(NSNumber(value: Double.nan)), 0)
        XCTAssertEqual(Browser.unitShare("1"), 0)
        XCTAssertEqual(Browser.unitShare(nil), 0)
        for value in [Double.nan, .infinity, -.infinity, 1e300, -1e300] {
            XCTAssertTrue((0...100).contains(Int(Browser.unitShare(NSNumber(value: value)) * 100)))
        }
    }

    /// One black look changes nothing; two in a row at one page switch it; only a page the app
    /// switched itself, and then saw the images of, is remembered.
    func testMirrorChecksNeedTwoLooksAndTheirOwnSwitch() {
        var checks = Browser.MirrorChecks()
        XCTAssertEqual(checks.note(.canvasMissing, path: "canvas", page: "a"), .nothing)
        XCTAssertEqual(checks.note(.inconclusive, path: "canvas", page: "a"), .nothing)
        XCTAssertEqual(checks.note(.canvasMissing, path: "canvas", page: "a"), .switchToImages)
        XCTAssertEqual(checks.note(.canvasMissing, path: "canvas", page: "a"), .nothing, "switched once")
        XCTAssertEqual(checks.note(.inSnapshot, path: "image", page: "a"), .rememberImages)

        // A cut to black or a scroll in the second between the page's frame and the snapshot: one
        // black look, then the canvas is seen. Nothing switches, and what was remembered is dropped.
        checks = Browser.MirrorChecks()
        XCTAssertEqual(checks.note(.canvasMissing, path: "canvas", page: "a"), .nothing)
        XCTAssertEqual(checks.note(.inSnapshot, path: "canvas", page: "a"), .forgetImages)
        XCTAssertEqual(checks.note(.canvasMissing, path: "canvas", page: "a"), .nothing)

        // Another page (or the same tab at another address) starts its own count.
        checks = Browser.MirrorChecks()
        XCTAssertEqual(checks.note(.canvasMissing, path: "canvas", page: "a"), .nothing)
        XCTAssertEqual(checks.note(.canvasMissing, path: "canvas", page: "b"), .nothing)
        XCTAssertEqual(checks.note(.canvasMissing, path: "canvas", page: "b"), .switchToImages)
        XCTAssertEqual(checks.note(.inSnapshot, path: "image", page: "c"), .nothing)

        // A page that only says "image, and lit" was never switched by the app: not remembered.
        checks = Browser.MirrorChecks()
        XCTAssertEqual(checks.note(.inSnapshot, path: "image", page: "a"), .nothing)
        XCTAssertEqual(checks.note(.imageMissing, path: "image", page: "a"), .nothing)
    }

    /// The remembered image path lapses after a week and with an iOS update.
    func testMirrorImageMemoLapses() {
        let then = Date(timeIntervalSince1970: 1_800_000_000)
        let memo = WebBridge.mirrorImageMemo(os: "Version 27.2 (Build 1)", now: then)
        XCTAssertTrue(WebBridge.mirrorImageRemembered(memo, os: "Version 27.2 (Build 1)", now: then.addingTimeInterval(6 * 86400)))
        XCTAssertFalse(WebBridge.mirrorImageRemembered(memo, os: "Version 27.2 (Build 1)", now: then.addingTimeInterval(8 * 86400)))
        XCTAssertFalse(WebBridge.mirrorImageRemembered(memo, os: "Version 27.3 (Build 2)", now: then))
        XCTAssertFalse(WebBridge.mirrorImageRemembered(memo, os: "Version 27.2 (Build 1)", now: then.addingTimeInterval(-60)))
        XCTAssertFalse(WebBridge.mirrorImageRemembered(nil, os: "x", now: then))
        XCTAssertFalse(WebBridge.mirrorImageRemembered("yes", os: "x", now: then))
        XCTAssertFalse(WebBridge.mirrorImageRemembered("|x", os: "x", now: then))
    }

    /// The protected-video notice: once a page, and not within half a minute of the last.
    func testNoticeGate() {
        var gate = Browser.NoticeGate()
        XCTAssertTrue(gate.allow(page: "a", now: 100))
        XCTAssertFalse(gate.allow(page: "a", now: 103), "a page posting it again every few seconds")
        XCTAssertFalse(gate.allow(page: "a", now: 1000), "once for a page")
        XCTAssertFalse(gate.allow(page: "b", now: 1010 - 900), "another address inside half a minute")
        XCTAssertTrue(gate.allow(page: "b", now: 131))
        XCTAssertTrue(gate.allow(page: "a", now: 200), "back on the first page later")
    }

    /// Lines a page can cause are limited in the app, whatever the page's script does.
    func testPageLineLimiter() {
        var limiter = Browser.LineLimiter(burst: 3, perSecond: 2)
        XCTAssertTrue(limiter.allow(now: 10).allowed)
        XCTAssertTrue(limiter.allow(now: 10).allowed)
        XCTAssertTrue(limiter.allow(now: 10).allowed)
        XCTAssertFalse(limiter.allow(now: 10).allowed)
        XCTAssertFalse(limiter.allow(now: 10.1).allowed)
        let next = limiter.allow(now: 10.6)
        XCTAssertTrue(next.allowed)
        XCTAssertEqual(next.dropped, 2)
        XCTAssertEqual(limiter.allow(now: 60).dropped, 0)
        var passed = 0
        for i in 0..<10_000 where limiter.allow(now: 60 + Double(i) * 0.001).allowed { passed += 1 }
        XCTAssertLessThanOrEqual(passed, 3 + 2 * 10 + 1)
    }

    func testSnapshotLuma() {
        // 4x4 BGRA, black but for a white pixel at column 3, row 0.
        var pixels = [UInt8](repeating: 0, count: 4 * 4 * 4)
        pixels.replaceSubrange(12..<16, with: [255, 255, 255, 255])
        XCTAssertEqual(WebTab.maxLuma(bgra: pixels, width: 4, height: 4, unit: CGRect(x: 0, y: 0, width: 1, height: 1)), 255)
        XCTAssertEqual(WebTab.maxLuma(bgra: pixels, width: 4, height: 4, unit: CGRect(x: 0, y: 0.5, width: 1, height: 0.5)), 0)
        XCTAssertEqual(WebTab.maxLuma(bgra: pixels, width: 4, height: 4, unit: CGRect(x: 0.75, y: 0, width: 0.5, height: 0.25)), 255)
        XCTAssertNil(WebTab.maxLuma(bgra: pixels, width: 4, height: 4, unit: CGRect(x: 1.5, y: 0, width: 0.5, height: 0.5)))
        XCTAssertNil(WebTab.maxLuma(bgra: [], width: 4, height: 4, unit: CGRect(x: 0, y: 0, width: 1, height: 1)))
        // Green weighs most, as the page's own measure does.
        let green = [UInt8](repeating: 0, count: 4).enumerated().map { $0.offset == 1 ? UInt8(255) : 0 }
        XCTAssertEqual(WebTab.maxLuma(bgra: green, width: 1, height: 1, unit: CGRect(x: 0, y: 0, width: 1, height: 1)), 159)
    }

    /// The local player's no-picture watchdog and its log text.
    func testVideoWatchdog() {
        XCTAssertNil(VideoPlayer.nextRetry(stage: 0, waited: 1.9))
        XCTAssertEqual(VideoPlayer.nextRetry(stage: 0, waited: 2.1), 1)
        XCTAssertEqual(VideoPlayer.nextRetry(stage: 1, waited: 2.1), 2)
        XCTAssertNil(VideoPlayer.nextRetry(stage: 2, waited: 60))
        XCTAssertEqual(VideoPlayer.fourCC(0x68766331), "hvc1")
        XCTAssertEqual(VideoPlayer.fourCC(0x00000001), "????")
        XCTAssertEqual(VideoPlayer.describe(nil), "format unknown")
        // A stream has no tracks to ask before it plays: the log must not say it has no video.
        XCTAssertEqual(VideoPlayer.formatWithoutTrack(remote: true), "a stream, its format not known before it plays")
        XCTAssertEqual(VideoPlayer.formatWithoutTrack(remote: false), "no video track")
    }

    // MARK: What the log says about a page

    func testThePrivateTabLeavesNothingInTheLog() {
        let secret = "https://example.com/search?q=private+words"
        let error = NSError(domain: NSURLErrorDomain, code: -1003, userInfo: [NSLocalizedDescriptionKey: "Can't open \(secret)"])
        for line in [PageLogText.site("example.com", isPrivate: true), PageLogText.failure(error, isPrivate: true)] {
            XCTAssertFalse(line.contains("example"), line)
            XCTAssertFalse(line.contains("private+words"), line)
        }
        XCTAssertTrue(PageLogText.failure(error, isPrivate: true).contains("-1003"))
    }

    func testANormalTabLeavesOnlyTheSite() {
        XCTAssertEqual(PageLogText.site(URL(string: "https://example.com/a?q=words")?.host, isPrivate: false), "example.com")
        XCTAssertEqual(PageLogText.site(nil, isPrivate: false), "a page with no site")
    }

    func testPrivateLinesFromEarlierVersionsAreTakenOut() {
        let old = """
        10:00:00.000 Log [WebXR] New private tab 2
        10:00:01.000 Log [WebXR] Loaded https://example.com/?q=words (private)
        10:00:02.000 Log [WebXR] Loaded https://example.org/

        """
        XCTAssertEqual(PageLogText.withoutPrivatePages(old), """
        10:00:00.000 Log [WebXR] New private tab 2
        10:00:02.000 Log [WebXR] Loaded https://example.org/

        """)
        XCTAssertNil(PageLogText.withoutPrivatePages("10:00:00.000 Log [AR] World tracking started\n"))
    }
}
