import Foundation

/// The folder the device recorder writes traces into: names, listing, the size cap and the
/// delete-oldest policy. Pure file handling with the folder passed in; no clock (a file's age is
/// its name, which starts with the session's stamp, so name order is age order).
public enum TraceStore {
    public static let namePrefix = "handtrace-"
    public static let fileExtension = "jsonl"

    public struct Entry: Equatable, Sendable {
        public var url: URL
        public var bytes: Int64
        public var name: String { url.lastPathComponent }
    }

    /// `handtrace-<stamp>-<device>-<source>`: the stamp first so names sort oldest to newest. Device and source are reduced to
    /// letters, digits and dashes (an iPhone's model identifier has a comma).
    public static func fileStem(stamp: String, device: String, source: String) -> String {
        "\(namePrefix)\(clean(stamp))-\(clean(device))-\(clean(source))"
    }

    /// The file of one part of a session (a long session rotates into parts).
    public static func fileName(stem: String, part: Int) -> String {
        "\(stem)-p\(String(format: "%02d", part)).\(fileExtension)"
    }

    /// The session stem and part number of a trace's file name ("...-p02.jsonl"), nil for any other name.
    public static func parse(name: String) -> (stem: String, part: Int)? {
        guard name.hasSuffix("." + fileExtension) else { return nil }
        let base = String(name.dropLast(fileExtension.count + 1))
        guard let dash = base.lastIndex(of: "-"), base[base.index(after: dash)...].hasPrefix("p"),
              let part = Int(base[base.index(dash, offsetBy: 2)...]) else { return nil }
        return (String(base[..<dash]), part)
    }

    static func clean(_ text: String) -> String {
        let kept = text.unicodeScalars.map { s -> Character in
            (s.isASCII && (CharacterSet.alphanumerics.contains(s) || s == "-")) ? Character(s) : "-"
        }
        let out = String(kept)
        return out.isEmpty ? "x" : out
    }

    /// The traces in a folder, oldest first (by name).
    public static func list(in directory: URL) -> [Entry] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasPrefix(namePrefix) && $0.hasSuffix("." + fileExtension) }.sorted().compactMap { name in
            let url = directory.appendingPathComponent(name)
            guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber else { return nil }
            return Entry(url: url, bytes: size.int64Value)
        }
    }

    public static func totalBytes(in directory: URL) -> Int64 { list(in: directory).reduce(0) { $0 + $1.bytes } }

    /// The newest session in a folder that is finished (not the one `writing` names a file of) and holds something: its parts, in
    /// order, and the day it was made ("yyyyMMdd", from its name). What "send the last recording" sends.
    public static func latestSession(in directory: URL, writing: String? = nil) -> (day: String, parts: [URL])? {
        let busy = writing.flatMap { parse(name: $0)?.stem }
        var sessions: [String: [(part: Int, url: URL)]] = [:]
        for entry in list(in: directory) where entry.bytes > 0 {
            guard let s = parse(name: entry.name), s.stem != busy else { continue }
            sessions[s.stem, default: []].append((s.part, entry.url))
        }
        guard let newest = sessions.keys.max(), let parts = sessions[newest] else { return nil }
        return (String(newest.dropFirst(namePrefix.count).prefix(8)), parts.sorted { $0.part < $1.part }.map(\.url))
    }

    /// Deletes the oldest traces, never one named in `keeping`, until the rest (those not kept) add up to at most `budget` bytes.
    /// Returns the names deleted. A file that cannot be deleted is skipped.
    @discardableResult
    public static func trim(in directory: URL, budget: Int64, keeping: Set<String> = []) -> [String] {
        var others = list(in: directory).filter { !keeping.contains($0.name) }
        var total = others.reduce(0) { $0 + $1.bytes }
        var deleted: [String] = []
        while total > max(budget, 0), !others.isEmpty {
            let oldest = others.removeFirst()
            do { try FileManager.default.removeItem(at: oldest.url) } catch { continue }
            total -= oldest.bytes
            deleted.append(oldest.name)
        }
        return deleted
    }

    /// Deletes every trace except those named in `keeping`; returns how many went.
    @discardableResult
    public static func deleteAll(in directory: URL, keeping: Set<String> = []) -> Int {
        var count = 0
        for entry in list(in: directory) where !keeping.contains(entry.name) {
            if (try? FileManager.default.removeItem(at: entry.url)) != nil { count += 1 }
        }
        return count
    }
}
