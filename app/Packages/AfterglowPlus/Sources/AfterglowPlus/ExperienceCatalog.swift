import Foundation

/// The WebXR catalog: a JSON file on the app's site, a copy of it in the app for the first launch
/// and for being offline, and the last good download in the caches. What it says is only ever
/// shown and linked to, and everything in it is checked first: a file that is broken, too big or
/// from a newer format leaves the last good one standing.
public struct ExperienceCatalog: Codable, Equatable, Sendable {
    /// The format this app reads. A file with a higher number is left alone.
    public static let format = 1
    public static let maxBytes = 512 * 1024
    static let maxEntries = 400

    public struct Entry: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var title: String
        public var author: String?
        public var url: String
        /// "vr", "ar" or "both".
        public var kind: String
        /// One of the file's categories.
        public var category: String
        /// "look" (nothing to press), "gaze" (look and tap) or "pinch" (hands).
        public var input: String
        public var summary: String
        /// The summary in the app's other languages, by code.
        public var summaries: [String: String]?
        /// A caution to show with it, for example strong motion: "motion", "flashing" or "sound".
        public var cautions: [String]?
        /// The page shows its VR button only to a headset's browser, so the app's browser says it is one there.
        public var headset: Bool?

        public init(id: String, title: String, author: String? = nil, url: String, kind: String = "vr", category: String, input: String = "look",
                    summary: String, summaries: [String: String]? = nil, cautions: [String]? = nil, headset: Bool? = nil) {
            self.id = id; self.title = title; self.author = author; self.url = url; self.kind = kind
            self.category = category; self.input = input; self.summary = summary; self.summaries = summaries; self.cautions = cautions; self.headset = headset
        }

        public func summary(in language: String) -> String { summaries?[language] ?? summary }

        var isSound: Bool {
            guard !id.isEmpty, id.count <= 64, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
                  !title.isEmpty, title.count <= 80, summary.count <= 200, (author ?? "").count <= 80,
                  ["vr", "ar", "both"].contains(kind), ["look", "gaze", "pinch"].contains(input),
                  url.count <= 500, let u = URL(string: url), u.scheme == "https", let host = u.host, host.contains("."), u.user == nil, u.password == nil else { return false }
            return true
        }
    }

    public var format: Int
    public var updated: String
    /// In the order they are shown.
    public var categories: [String]
    public var experiences: [Entry]

    public init(format: Int = ExperienceCatalog.format, updated: String, categories: [String], experiences: [Entry]) {
        self.format = format; self.updated = updated; self.categories = categories; self.experiences = experiences
    }

    /// Reads a catalog file, dropping entries that are not sound. Nil when it is no catalog, is from
    /// a newer format, or has nothing left.
    public static func parse(_ data: Data) -> ExperienceCatalog? {
        guard data.count <= maxBytes else { return nil }
        struct Loose: Decodable {
            var format: Int, updated: String, categories: [String], experiences: [Failable]
            struct Failable: Decodable {
                var entry: Entry?
                init(from decoder: Decoder) throws { entry = try? Entry(from: decoder) }
            }
        }
        guard let loose = try? JSONDecoder().decode(Loose.self, from: data), loose.format <= format, loose.format > 0 else { return nil }
        var seen = Set<String>()
        let categories = loose.categories.filter { !$0.isEmpty && $0.count <= 40 }
        let entries = loose.experiences.compactMap(\.entry).filter { $0.isSound && categories.contains($0.category) && seen.insert($0.id).inserted }
        guard !entries.isEmpty else { return nil }
        return ExperienceCatalog(format: loose.format, updated: String(loose.updated.prefix(20)), categories: categories, experiences: Array(entries.prefix(maxEntries)))
    }

    /// The entry a page belongs to: its own page, or anything below an entry whose address is a folder.
    public func entry(for page: URL) -> Entry? {
        guard let host = ExperienceKey.host(of: page) else { return nil }
        let path = ExperienceKey.path(of: page)
        var best: (entry: Entry, length: Int)?
        for entry in experiences {
            guard let url = URL(string: entry.url), ExperienceKey.host(of: url) == host else { continue }
            let own = ExperienceKey.path(of: url)
            let folder = own.hasSuffix("/") ? own : own + "/"
            guard path == own || path + "/" == folder || (own.hasSuffix("/") && path.hasPrefix(folder)) else { continue }
            if own.count > (best?.length ?? -1) { best = (entry, own.count) }
        }
        return best?.entry
    }
}

/// What counts as one experience: an entry of the catalog, or else a site. On hosts that hold many
/// people's or many separate pages (github.io, itch.io, threejs.org) the first part of the path counts too.
public enum ExperienceKey {
    static let shared = ["github.io", "gitlab.io", "itch.io", "codepen.io", "threejs.org", "aframe.io", "glitch.me", "netlify.app"]

    static func host(of url: URL) -> String? {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    static func path(of url: URL) -> String {
        // URL.path drops a trailing slash, which says whether an address is a folder.
        let path = URLComponents(url: url, resolvingAgainstBaseURL: true)?.path ?? url.path
        if path.isEmpty { return "/" }
        return path.hasSuffix("/index.html") ? String(path.dropLast("index.html".count)) : path
    }

    public static func of(_ page: URL, in catalog: ExperienceCatalog?) -> String? {
        guard page.scheme == "https" || page.scheme == "http", let host = host(of: page) else { return nil }
        if let entry = catalog?.entry(for: page) { return "catalog:" + entry.id }
        if shared.contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            let first = path(of: page).split(separator: "/").first.map(String.init) ?? ""
            return host + "/" + first
        }
        return host
    }
}
