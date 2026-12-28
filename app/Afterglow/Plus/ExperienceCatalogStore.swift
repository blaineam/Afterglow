import AfterglowPlus
import Foundation

/// The WebXR catalog's file: the app carries a copy, and once a day, when the browser's start page
/// is shown, asks the app's site whether there is a newer one. The last good download is kept in
/// the caches. The request carries nothing about the wearer. Logs [Catalog].
@MainActor
final class ExperienceCatalogStore {
    static let shared = ExperienceCatalogStore()

    /// Where the file is published: beside Afterglow's page on the site.
    static let address = URL(string: "https://wemiller.com/apps/afterglow/webxr-catalog.json")!
    static let interval: TimeInterval = 86_400

    private(set) var catalog: ExperienceCatalog?
    /// The catalog changed: the start page shows it.
    var onChange: (() -> Void)?

    private let file: URL
    private let defaults: UserDefaults
    private let fetch: @Sendable (URLRequest) async throws -> (Data, URLResponse)
    private var asking = false
    private static let checkedKey = "catalog.checked", tagKey = "catalog.etag"

    init(bundled: Data? = Bundle.main.url(forResource: "webxr-catalog", withExtension: "json").flatMap { try? Data(contentsOf: $0) },
         file: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("webxr-catalog.json"),
         defaults: UserDefaults = .standard,
         fetch: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await ExperienceCatalogStore.session.data(for: $0) }) {
        self.file = file
        self.defaults = defaults
        self.fetch = fetch
        let shipped = bundled.flatMap(ExperienceCatalog.parse)
        let saved = (try? Data(contentsOf: file)).flatMap(ExperienceCatalog.parse)
        // An update of the app can carry a newer file than the one downloaded before it.
        if let saved, let shipped { catalog = saved.updated >= shipped.updated ? saved : shipped } else { catalog = saved ?? shipped }
        if saved == nil { defaults.removeObject(forKey: Self.tagKey) }
        if catalog == nil { log("[Catalog] No catalog in the app") }
    }

    /// No cookies, no cache of its own: the tag below is what saves the download.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    /// Asks for a newer file, at most once a day. A failure leaves everything as it was and may ask again in an hour.
    func refreshIfDue(now: Date = Date()) async {
        let checked = defaults.double(forKey: Self.checkedKey)
        let since = now.timeIntervalSince1970 - checked
        guard !asking, since >= Self.interval || since < 0 else { return }
        asking = true
        defer { asking = false }
        defaults.set(now.timeIntervalSince1970 - Self.interval + 3600, forKey: Self.checkedKey)
        var request = URLRequest(url: Self.address, cachePolicy: .reloadIgnoringLocalCacheData)
        if let tag = defaults.string(forKey: Self.tagKey) { request.setValue(tag, forHTTPHeaderField: "If-None-Match") }
        guard let (data, response) = try? await fetch(request), let http = response as? HTTPURLResponse else { log("[Catalog] Could not reach the site"); return }
        switch http.statusCode {
        case 304:
            defaults.set(now.timeIntervalSince1970, forKey: Self.checkedKey)
        case 200:
            guard let next = ExperienceCatalog.parse(data) else { log("[Catalog] The site's file can't be used (\(data.count) bytes)"); return }
            defaults.set(now.timeIntervalSince1970, forKey: Self.checkedKey)
            // Never back to an older list than the one in hand.
            guard next.updated >= (catalog?.updated ?? "") else { return }
            do { try data.write(to: file, options: .atomic) } catch { log("[Catalog] Could not keep the file: \(error.localizedDescription)"); return }
            defaults.set(http.value(forHTTPHeaderField: "Etag"), forKey: Self.tagKey)
            let changed = next != catalog
            catalog = next
            log("[Catalog] \(next.experiences.count) experiences, updated \(next.updated)")
            if changed { onChange?() }
        default:
            log("[Catalog] The site answered \(http.statusCode)")
        }
    }

    /// What the start page draws: the categories in order, each with its experiences, in the app's language.
    func startPageLists(language: String = ExperienceCatalogStore.language, held: Set<String> = [], limited: Bool = false) -> [[String: Any]] {
        guard let catalog else { return [] }
        return catalog.categories.compactMap { category in
            let entries = catalog.experiences.filter { $0.category == category }
            guard !entries.isEmpty else { return nil }
            return ["title": Self.name(ofCategory: category), "items": entries.map { entry -> [String: Any] in
                var item: [String: Any] = ["url": entry.url, "title": entry.title, "summary": entry.summary(in: language), "tags": Self.tags(of: entry)]
                if let author = entry.author { item["author"] = author }
                if limited, held.contains("catalog:" + entry.id) { item["held"] = true }
                return item
            }]
        }
    }

    /// The app's language as the file's `summaries` name them.
    static var language: String { Bundle.main.preferredLocalizations.first ?? "en" }

    /// The file's own categories in the wearer's language; one the app doesn't know yet shows as written.
    static func name(ofCategory category: String) -> String {
        switch category {
        case "Places": return String(localized: "Places to be")
        case "Science": return String(localized: "Science")
        case "Learn": return String(localized: "Learn")
        case "Art and music": return String(localized: "Art and music")
        case "Games": return String(localized: "Games")
        case "Your room": return String(localized: "In your room")
        case "Hands": return String(localized: "Hands")
        default: return category
        }
    }

    static func tags(of entry: ExperienceCatalog.Entry) -> [String] {
        var tags: [String] = []
        if entry.kind == "ar" { tags.append(String(localized: "In your room")) }
        switch entry.input {
        case "look": tags.append(String(localized: "Just look"))
        case "gaze": tags.append(String(localized: "Look and tap"))
        default: tags.append(String(localized: "Pinch"))
        }
        for caution in entry.cautions ?? [] {
            switch caution {
            case "motion": tags.append(String(localized: "Strong motion"))
            case "flashing": tags.append(String(localized: "Flashing lights"))
            case "sound": tags.append(String(localized: "Needs sound"))
            case "heavy": tags.append(String(localized: "Large download"))
            default: break
            }
        }
        return tags
    }
}
