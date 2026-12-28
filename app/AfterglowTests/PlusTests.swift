import AfterglowPlus
import Metal
import MillerSuite
import WebKit
import XCTest
@testable import Afterglow

/// Afterglow Plus in the app: each lock, the headset's window, the plans waiting for the viewer to
/// come off, the week's experiences and the catalog's file. The rules themselves are tested in the
/// AfterglowPlus package.
@MainActor
final class PlusTests: XCTestCase {
    private var defaults: UserDefaults!
    private let device = MTLCreateSystemDefaultDevice()!
    private var now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: "PlusTests")
        defaults.removePersistentDomain(forName: "PlusTests")
    }

    private func plus(_ standing: PlusStanding = .free, forced: Bool? = nil, settled: Bool = true) -> Plus {
        standing.save(to: defaults)
        defaults.set(settled, forKey: Plus.settledKey)
        return Plus(defaults: defaults, forced: forced, clock: { [weak self] in self?.now ?? Date() })
    }

    func testStandingIsThereAtLaunch() {
        XCTAssertFalse(plus().isPaid)
        XCTAssertFalse(plus().allows(.filesPlayer))
        XCTAssertTrue(plus(PlusStanding(ownPlan: true)).allows(.filesPlayer))
        XCTAssertTrue(plus(PlusStanding(bundle: true)).allows(.gameStreaming))
        XCTAssertTrue(plus(forced: true).allows(.gameStreaming))
        XCTAssertFalse(plus(PlusStanding(ownPlan: true), forced: false).allows(.filesPlayer))
    }

    /// Before the App Store has answered for the first time, nobody loses what the app could already do.
    func testNothingLocksBeforeTheFirstAnswer() {
        let plus = plus(settled: false)
        XCTAssertTrue(plus.allows(.filesPlayer))
        XCTAssertTrue(plus.allows(.unlimitedExperiences))
        XCTAssertFalse(plus.allows(.gameStreaming))
        XCTAssertFalse(plus.isPaid)
    }

    func testEveryFeatureHasWords() {
        for feature in PlusFeature.allCases {
            XCTAssertFalse(feature.title.isEmpty)
            XCTAssertFalse(feature.detail.isEmpty)
            XCTAssertNotNil(UIImage(systemName: feature.symbol), "\(feature) has no symbol \(feature.symbol)")
        }
    }

    // MARK: The week's experiences

    private func page(_ n: Int) -> URL { URL(string: "https://place\(n).example.com/")! }

    func testAFourthExperienceIsHeldBackAndCanBeSwappedIn() {
        let plus = plus()
        for n in 1...3 {
            XCTAssertTrue(plus.mayStartExperience(at: page(n), title: "Place \(n)", isPrivate: false))
            plus.countExperience(at: page(n), title: "Place \(n)", isPrivate: false)
        }
        XCTAssertTrue(plus.mayStartExperience(at: page(2), title: "Place 2", isPrivate: false))
        XCTAssertFalse(plus.mayStartExperience(at: page(4), title: "Place 4", isPrivate: false))
        XCTAssertEqual(plus.waitingExperience?.title, "Place 4")

        let window = PlusWindow(device: device, plus: plus)
        var swapped: String?, closed = false
        window.onSwapped = { swapped = $0 }
        window.onClose = { closed = true }
        window.show(.unlimitedExperiences)
        XCTAssertEqual(window.page, .experiences)
        XCTAssertEqual(window.panel.buttons.filter { $0.id.hasPrefix("swap:") }.map(\.label), ["Place 1", "Place 2", "Place 3"])
        window.press("swap:0")
        XCTAssertEqual(swapped, "Place 4")
        XCTAssertTrue(closed)
        XCTAssertTrue(plus.mayStartExperience(at: page(4), title: "Place 4", isPrivate: false))
        XCTAssertFalse(plus.mayStartExperience(at: page(1), title: "Place 1", isPrivate: false))

        // Kept across launches, and gone with the week.
        XCTAssertEqual(self.plus().heldExperiences.count, 3)
        now += 8 * 86_400
        XCTAssertTrue(plus.mayStartExperience(at: page(1), title: "Place 1", isPrivate: false))
        XCTAssertTrue(plus.heldExperiences.isEmpty)
    }

    func testAskingAloneCountsNothing() {
        let plus = plus()
        for n in 1...5 { XCTAssertTrue(plus.mayStartExperience(at: page(n), title: "", isPrivate: false)) }
        XCTAssertTrue(plus.heldExperiences.isEmpty)
    }

    func testAPrivatePageIsCountedWithoutItsName() {
        let plus = plus()
        plus.countExperience(at: page(1), title: "Secret", isPrivate: true)
        XCTAssertEqual(plus.heldExperiences.count, 1)
        XCTAssertFalse("\(plus.heldExperiences)".contains("Secret"))
        XCTAssertFalse("\(plus.heldExperiences)".contains("place1"))
        plus.countExperience(at: page(1), title: "Secret", isPrivate: true)
        XCTAssertEqual(plus.heldExperiences.count, 1)
    }

    func testPlusHasNoLimit() {
        let plus = plus(PlusStanding(ownPlan: true))
        for n in 1...9 { plus.countExperience(at: page(n), title: "", isPrivate: false) }
        XCTAssertTrue(plus.mayStartExperience(at: page(10), title: "", isPrivate: false))
        XCTAssertTrue(plus.heldExperiences.isEmpty)
    }

    // MARK: The headset's window and the plans

    func testNothingIsSoldInTheViewer() {
        let plus = plus()
        let window = PlusWindow(device: device, plus: plus)
        window.show(.filesPlayer)
        XCTAssertEqual(window.panel.buttons.filter { $0.id.hasPrefix("feature:") }.count, PlusFeature.offered.count)
        XCTAssertFalse(window.panel.buttons.contains { $0.label.contains("$") })
        window.press("plans")
        XCTAssertTrue(plus.handoff.waiting)
        XCTAssertEqual(plus.handoff.wanted, .filesPlayer)
        XCTAssertFalse(plus.plansShown)
        // A session is running, then it is over but the viewer is still on, then the phone is upright.
        plus.tick(.init(immersive: true, gravityAlongPhone: -1), now: 0)
        plus.tick(.init(immersive: true, gravityAlongPhone: -1), now: 5)
        XCTAssertFalse(plus.plansShown)
        plus.tick(.init(gravityAlongPhone: 0), now: 6)
        XCTAssertFalse(plus.plansShown)
        plus.tick(.init(gravityAlongPhone: -1), now: 7)
        plus.tick(.init(gravityAlongPhone: -1), now: 8.1)
        XCTAssertTrue(plus.plansShown)
        XCTAssertEqual(plus.asked, .filesPlayer)
        XCTAssertFalse(plus.handoff.waiting)
    }

    func testAPayingWearerSeesNoOffer() {
        let window = PlusWindow(device: device, plus: plus(PlusStanding(bundle: true)))
        window.show(nil)
        XCTAssertFalse(window.panel.buttons.contains { $0.id == "plans" })
        XCTAssertTrue(window.panel.buttons.filter { $0.id.hasPrefix("feature:") }.allSatisfy { $0.icon == "checkmark.circle.fill" })
        window.render()
        XCTAssertNotNil(window.panel.texture)
    }

    func testButtonsDoNotOverlap() {
        let plus = plus()
        let window = PlusWindow(device: device, plus: plus)
        for n in 1...3 { plus.countExperience(at: page(n), title: "Place \(n)", isPrivate: false) }
        _ = plus.mayStartExperience(at: page(4), title: "Place 4", isPrivate: false)
        for feature in [nil, PlusFeature.passcodeLock, .unlimitedExperiences] {
            window.show(feature)
            let home = HomeMenu(device: device)
            for buttons in [window.panel.buttons, home.panel.buttons] {
                for (i, a) in buttons.enumerated() {
                    XCTAssertTrue(CGRect(x: 0, y: 0, width: 1, height: 1).contains(a.rect), "\(a.id) runs off the panel")
                    for b in buttons.dropFirst(i + 1) {
                        let shared = a.rect.intersection(b.rect)
                        XCTAssertTrue(shared.isNull || shared.width < 1e-6 || shared.height < 1e-6, "\(a.id) and \(b.id) overlap")
                    }
                }
            }
        }
    }

    // MARK: The locks

    func testTheTrackerAndThePasscodeInSettings() {
        let settings = Settings(launchOptions: [:], persist: false)
        let window = SettingsWindow(device: device, settings: settings)
        var asked: [PlusFeature] = []
        window.onLocked = { asked.append($0) }
        window.allows = { _ in false }
        window.layout()
        XCTAssertEqual(window.panel.buttons.first { $0.id == "toggle:tracker" }?.icon, "lock.fill")
        window.press("toggle:tracker")
        XCTAssertFalse(settings.ownTracker)
        XCTAssertEqual(asked, [.ultraWideTracking])
        // On from before: it can always be switched off.
        settings.ownTracker = true
        window.press("toggle:tracker")
        XCTAssertFalse(settings.ownTracker)
        window.allows = { _ in true }
        window.press("toggle:tracker")
        XCTAssertTrue(settings.ownTracker)
        XCTAssertNil(window.panel.buttons.first { $0.id == "toggle:passcode" }?.icon)
    }

    func testPlaces() {
        let saved = ["places.choice", "places.night"].map { ($0, UserDefaults.standard.object(forKey: $0)) }
        defer { for (key, value) in saved { UserDefaults.standard.set(value, forKey: key) } }
        let places = PlacesApp(device: device)
        var asked: [PlusFeature] = []
        places.onLocked = { asked.append($0) }
        places.allows = { _ in false }
        let bundled = Bundle.main.urls(forResourcesWithExtension: "jpg", subdirectory: "Places") ?? []
        XCTAssertGreaterThan(bundled.count, FreePlaces.names.count)
        let free = bundled.filter { PlacesApp.needs("pano:" + $0.path) == nil }
        XCTAssertEqual(free.count, FreePlaces.names.count, "every free place is in the app")
        let locked = bundled.first { PlacesApp.needs("pano:" + $0.path) == .allPlaces }!
        _ = places.press("pano:" + locked.path)
        XCTAssertEqual(places.choice, .synthwave)
        _ = places.press("pano:/somewhere/mine.jpg")
        XCTAssertEqual(asked, [.allPlaces, .ownPlaces])
        XCTAssertEqual(PlacesApp.needs("lib:1"), .ownPlaces)
        XCTAssertNil(PlacesApp.needs("room"))
        _ = places.press("pano:" + free[0].path)
        XCTAssertEqual(places.choice, .panorama(URL(fileURLWithPath: free[0].path)))
        places.generate(prompt: "a lake")
        XCTAssertFalse(places.generating)
        XCTAssertEqual(asked.last, .ownPlaces)
        places.allows = { _ in true }
        _ = places.press("pano:" + locked.path)
        XCTAssertEqual(places.choice, .panorama(URL(fileURLWithPath: locked.path)))
    }

    // MARK: The bundles

    /// A store that can't be read is not a store without a purchase; a purchase that is over is.
    func testAStoreThatCannotBeReadIsNotANo() {
        XCTAssertFalse(SuiteLink.unread([]))
        XCTAssertFalse(SuiteLink.unread(["verify: expired", "keychain save: -34018"]))
        XCTAssertTrue(SuiteLink.unread(["verify: expired", "keychain: -25308"]))
    }

    func testAfterglowIsOneOfTheGames() {
        XCTAssertEqual(SuiteLink.catalog(registry: nil).family(of: SuiteLink.bundleID), .game)
        XCTAssertTrue(SuiteTier.playerWon.covers(.game))
        XCTAssertTrue(SuiteTier.ultimate.covers(.game))
        XCTAssertFalse(SuiteTier.suite.covers(.game))
        let list = SuiteLink.catalog(registry: Data(#"{"games":["com.example.game"],"utilities":["com.example.tool"]}"#.utf8))
        XCTAssertEqual(list.sellingBundleIDs, ["com.example.game", "com.example.tool", SuiteLink.bundleID])
    }

    func testTheRootCertificateIsApples() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "AppleRootCA-G3", withExtension: "cer"))
        let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, Data(contentsOf: url) as CFData))
        XCTAssertEqual(SecCertificateCopySubjectSummary(certificate) as String?, "Apple Root CA - G3")
    }

    func testPlanNames() {
        XCTAssertEqual(PlusPaywall.name(tier: .playerWon, kind: .yearly), "Player Won Yearly")
        XCTAssertEqual(PlusPaywall.name(tier: .ultimate, kind: .lifetime), "Miller Ultimate Lifetime")
        XCTAssertEqual(PlusPaywall.name(tier: nil, kind: .monthly), "Monthly")
        XCTAssertEqual(PlusPaywall.localized("Purchases restored."), "Purchases restored.")
        XCTAssertEqual(PlusPaywall.localized("Something new"), "Something new")
    }

    // MARK: The catalog's file

    private func catalogFile(_ updated: String, count: Int = 1) -> Data {
        let entries = (0..<count).map { #"{"id":"e\#($0)","title":"E\#($0)","url":"https://e\#($0).example.com/","kind":"vr","category":"Science","input":"look","summary":"S","summaries":{"de":"D"}}"# }
        return Data(#"{"format":1,"updated":"\#(updated)","categories":["Science","Games"],"experiences":[\#(entries.joined(separator: ","))]}"#.utf8)
    }

    private final class Site: @unchecked Sendable {
        var status = 200, body = Data(), tag: String?
        private(set) var requests: [URLRequest] = []
        func answer(_ request: URLRequest) -> (Data, URLResponse) {
            requests.append(request)
            return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: tag.map { ["Etag": $0] })!)
        }
    }

    func testTheCatalogComesFromTheSiteAndIsKept() async {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("catalog-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let site = Site()
        let shipped = catalogFile("2026-12-28")
        func store() -> ExperienceCatalogStore { ExperienceCatalogStore(bundled: shipped, file: file, defaults: defaults, fetch: { site.answer($0) }) }
        let first = store()
        XCTAssertEqual(first.catalog?.experiences.count, 1)
        // A newer file is taken, once a day.
        site.body = catalogFile("2027-01-05", count: 3)
        site.tag = "\"abc\""
        await first.refreshIfDue(now: now)
        XCTAssertEqual(first.catalog?.experiences.count, 3)
        await first.refreshIfDue(now: now + 3600)
        XCTAssertEqual(site.requests.count, 1)
        // The next launch has it, and asks with its tag.
        let second = store()
        XCTAssertEqual(second.catalog?.updated, "2027-01-05")
        site.status = 304
        await second.refreshIfDue(now: now + 90_000)
        XCTAssertEqual(site.requests.last?.value(forHTTPHeaderField: "If-None-Match"), "\"abc\"")
        XCTAssertEqual(second.catalog?.experiences.count, 3)
        // Broken, older or missing files change nothing, and are asked for again within the day.
        for (status, body) in [(200, Data("<html>".utf8)), (200, catalogFile("2025-01-01")), (404, Data())] {
            site.status = status; site.body = body
            now += 200_000
            await second.refreshIfDue(now: now)
            XCTAssertEqual(second.catalog?.experiences.count, 3)
        }
        XCTAssertEqual(site.requests.count, 5)
    }

    func testTheStartPagesLists() {
        let store = ExperienceCatalogStore(bundled: catalogFile("2026-12-28", count: 2), file: URL(fileURLWithPath: "/nowhere"), defaults: defaults, fetch: { _ in throw URLError(.badURL) })
        let lists = store.startPageLists(language: "de", held: ["catalog:e1"], limited: true)
        XCTAssertEqual(lists.count, 1, "an empty category is left out")
        let items = lists[0]["items"] as! [[String: Any]]
        XCTAssertEqual(items.map { $0["summary"] as? String }, ["D", "D"])
        XCTAssertEqual(items.map { $0["held"] as? Bool }, [nil, true])
        XCTAssertTrue(JSONSerialization.isValidJSONObject(lists))
    }

    func testTheAppCarriesACatalogInItsLanguages() throws {
        let catalog = try XCTUnwrap(ExperienceCatalogStore.shared.catalog)
        XCTAssertGreaterThanOrEqual(catalog.experiences.count, 20)
        for entry in catalog.experiences { XCTAssertFalse(ExperienceCatalogStore.tags(of: entry).isEmpty) }
    }

    /// The start page as WebKit draws it, with the app's lists.
    func testTheStartPageDrawsTheCatalog() async throws {
        let page = try XCTUnwrap(WebBridge.startPage)
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 800))
        web.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        for _ in 0..<100 {
            if (try? await web.evaluateJavaScript("document.readyState === 'complete' && !!window.__afterglowLists")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let store = ExperienceCatalogStore(bundled: catalogFile("2026-12-28", count: 2), file: URL(fileURLWithPath: "/nowhere"), defaults: defaults, fetch: { _ in throw URLError(.badURL) })
        let lists: [String: Any] = ["bookmarks": [], "history": [], "catalog": store.startPageLists(), "limit": "This week: <b>none</b>"]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: lists), as: UTF8.self)
        _ = try await web.evaluateJavaScript(WebBridge.lists(json) + ";0")
        let seen = try await web.evaluateJavaScript("[document.getElementById('catalog').hidden, document.querySelectorAll('.card').length, document.querySelectorAll('#catalog-tabs button').length, document.getElementById('catalog-limit').textContent]") as? [Any]
        XCTAssertEqual(seen?[0] as? Bool, false)
        XCTAssertEqual(seen?[1] as? Int, 2)
        XCTAssertEqual(seen?[2] as? Int, 1)
        XCTAssertEqual(seen?[3] as? String, "This week: <b>none</b>", "words, not markup")
    }
}
