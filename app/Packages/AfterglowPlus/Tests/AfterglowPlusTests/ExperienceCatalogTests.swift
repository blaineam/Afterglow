import XCTest
@testable import AfterglowPlus

final class ExperienceCatalogTests: XCTestCase {
    private func entry(_ id: String, _ url: String, category: String = "Places") -> ExperienceCatalog.Entry {
        .init(id: id, title: id, url: url, category: category, summary: "s")
    }
    private func data(_ catalog: ExperienceCatalog) -> Data { try! JSONEncoder().encode(catalog) }
    private func url(_ text: String) -> URL { URL(string: text)! }

    /// The copy in the app reads whole: nothing in it is dropped.
    func testTheBundledCatalogIsSound() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../Afterglow/Plus/webxr-catalog.json").standardizedFileURL
        let raw = try Data(contentsOf: file)
        let catalog = try XCTUnwrap(ExperienceCatalog.parse(raw))
        let listed = try XCTUnwrap((JSONSerialization.jsonObject(with: raw) as? [String: Any])?["experiences"] as? [Any])
        XCTAssertEqual(catalog.experiences.count, listed.count)
        XCTAssertGreaterThanOrEqual(catalog.experiences.count, 20)
        for category in catalog.categories { XCTAssertTrue(catalog.experiences.contains { $0.category == category }, "nothing in \(category)") }
        for e in catalog.experiences {
            XCTAssertEqual(Set((e.summaries ?? [:]).keys), ["de", "es", "fr", "it", "ja", "ko", "pt-BR", "zh-Hans"], e.id)
            XCTAssertEqual(catalog.entry(for: url(e.url))?.id, e.id, "its own address finds another entry")
        }
    }

    func testUnsoundEntriesAreDropped() throws {
        let good = entry("good", "https://example.com/a")
        let bad = [
            entry("http", "http://example.com/b"), entry("script", "javascript:alert(1)"), entry("local", "https://localhost/x"),
            entry("login", "https://user:pass@example.com/"), entry("space id", "https://example.com/c"), entry("other", "https://example.com/d", category: "Nowhere"),
            entry("good", "https://example.com/again"),
        ]
        let catalog = ExperienceCatalog(updated: "2026-12-28", categories: ["Places"], experiences: [good] + bad)
        XCTAssertEqual(try XCTUnwrap(ExperienceCatalog.parse(data(catalog))).experiences, [good])
    }

    func testOneUnreadableEntryDoesNotSinkTheFile() throws {
        let json = #"{"format":1,"updated":"x","categories":["Places"],"experiences":[{"id":5},{"id":"a","title":"A","url":"https://example.com/","kind":"vr","category":"Places","input":"look","summary":"s","later":"field"}]}"#
        XCTAssertEqual(try XCTUnwrap(ExperienceCatalog.parse(Data(json.utf8))).experiences.map(\.id), ["a"])
    }

    func testBrokenNewerOrHugeFilesAreRefused() {
        XCTAssertNil(ExperienceCatalog.parse(Data("<html>404</html>".utf8)))
        XCTAssertNil(ExperienceCatalog.parse(Data()))
        let e = [entry("a", "https://example.com/")]
        XCTAssertNil(ExperienceCatalog.parse(data(ExperienceCatalog(format: 2, updated: "x", categories: ["Places"], experiences: e))))
        XCTAssertNil(ExperienceCatalog.parse(data(ExperienceCatalog(updated: "x", categories: ["Places"], experiences: []))))
        XCTAssertNil(ExperienceCatalog.parse(Data(repeating: 32, count: ExperienceCatalog.maxBytes + 1)))
    }

    func testSummaryInALanguage() {
        var e = entry("a", "https://example.com/")
        e.summaries = ["de": "Hallo"]
        XCTAssertEqual(e.summary(in: "de"), "Hallo")
        XCTAssertEqual(e.summary(in: "fr"), "s")
    }

    func testAPageFindsItsEntry() {
        let catalog = ExperienceCatalog(updated: "x", categories: ["Places"], experiences: [
            entry("site", "https://www.example.com/"), entry("sub", "https://example.com/world/"), entry("page", "https://threejs.org/examples/webxr_a.html"),
        ])
        XCTAssertEqual(catalog.entry(for: url("https://example.com"))?.id, "site")
        XCTAssertEqual(catalog.entry(for: url("https://example.com/any/page?x=1"))?.id, "site")
        XCTAssertEqual(catalog.entry(for: url("https://example.com/world/index.html"))?.id, "sub")
        XCTAssertEqual(catalog.entry(for: url("https://threejs.org/examples/webxr_a.html#x"))?.id, "page")
        XCTAssertNil(catalog.entry(for: url("https://threejs.org/examples/webxr_b.html")))
        XCTAssertNil(catalog.entry(for: url("https://other.com/")))
    }

    func testWhatCountsAsOneExperience() {
        let catalog = ExperienceCatalog(updated: "x", categories: ["Places"], experiences: [entry("eclipse", "https://worlds.example/ecl/")])
        func key(_ text: String) -> String? { ExperienceKey.of(url(text), in: catalog) }
        XCTAssertEqual(key("https://worlds.example/ecl/?enter"), "catalog:eclipse")
        XCTAssertEqual(key("https://www.site.com/a"), "site.com")
        XCTAssertEqual(key("https://site.com/b"), "site.com")
        XCTAssertEqual(key("https://someone.github.io/one/"), "someone.github.io/one")
        XCTAssertNotEqual(key("https://someone.github.io/one/"), key("https://someone.github.io/two/"))
        XCTAssertEqual(key("https://someone.github.io"), "someone.github.io/")
        XCTAssertNil(key("file:///start.html"))
        XCTAssertNil(key("afterglow://start"))
    }
}
