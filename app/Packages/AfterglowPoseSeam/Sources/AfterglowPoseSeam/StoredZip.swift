// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// A zip archive of stored (uncompressed) entries: the one file a person shares. Written and read
/// here, in pure Swift, because the platform has no zip API an app can call without a library, and
/// the recording's biggest part (grayscale images) gains little from compression. Any unzip tool
/// reads it (the Mac's `unzip` does, and the test runs it). No timestamps beyond the zip format's
/// fixed 1980 epoch are stored, so the archive carries nothing about when it was built.
///
/// Limits (the recording caps stay far under them): 65,535 entries, 4 GB in all (no zip64).
public enum StoredZip {
    public struct Failure: Error, CustomStringConvertible, Equatable {
        public var message: String
        public var description: String { "zip: \(message)" }
    }

    // MARK: CRC-32

    private static let table: [UInt32] = (0..<256).map { n in
        var c = UInt32(n)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
        return c
    }

    public static func crc32<S: Sequence>(_ bytes: S, from state: UInt32 = 0) -> UInt32 where S.Element == UInt8 {
        var c = ~state
        for b in bytes { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return ~c
    }

    /// Entry names the writer and the reader accept: relative, `/`-separated, no empty, "." or
    /// ".." parts, no backslash or control characters.
    public static func isSafe(name: String) -> Bool {
        guard !name.isEmpty, !name.hasPrefix("/"), name.utf8.count < 1024 else { return false }
        for u in name.unicodeScalars where u.value < 0x20 || u.value == 0x7F || u == "\\" { return false }
        return !name.split(separator: "/", omittingEmptySubsequences: false).contains { $0.isEmpty || $0 == "." || $0 == ".." }
    }

    // MARK: Writer

    public final class Writer {
        private struct Entry { var name: [UInt8]; var crc: UInt32; var size: UInt32; var offset: UInt32 }
        private let handle: FileHandle
        private var entries: [Entry] = []
        private var offset: UInt64 = 0
        private var finished = false

        /// Creates (or replaces) the file at `url`.
        public init(url: URL) throws {
            FileManager.default.createFile(atPath: url.path, contents: nil)
            handle = try FileHandle(forWritingTo: url)
        }

        deinit { if !finished { try? handle.close() } }

        private func put<T: FixedWidthInteger>(_ v: T, into d: inout Data) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
        }

        private func header(name: [UInt8], crc: UInt32, size: UInt32) -> Data {
            var d = Data()
            put(UInt32(0x04034B50), into: &d)
            put(UInt16(20), into: &d)          // version needed
            put(UInt16(0x0800), into: &d)      // names are UTF-8
            put(UInt16(0), into: &d)           // stored
            put(UInt16(0), into: &d)           // time: 00:00:00
            put(UInt16(0x0021), into: &d)      // date: 1980-01-01
            put(crc, into: &d)
            put(size, into: &d)                // compressed size
            put(size, into: &d)                // size
            put(UInt16(name.count), into: &d)
            put(UInt16(0), into: &d)           // no extra field
            d.append(contentsOf: name)
            return d
        }

        private func checkRoom(adding: Int) throws {
            guard entries.count < 65_535 else { throw Failure(message: "too many entries") }
            guard offset + UInt64(adding) < UInt64(UInt32.max) - (1 << 20) else { throw Failure(message: "archive over 4 GB") }
        }

        public func add(name: String, data: Data) throws {
            guard isSafe(name: name) else { throw Failure(message: "unsafe name \(name)") }
            let n = Array(name.utf8)
            try checkRoom(adding: data.count + n.count + 30)
            let crc = StoredZip.crc32(data)
            try handle.write(contentsOf: header(name: n, crc: crc, size: UInt32(data.count)))
            try handle.write(contentsOf: data)
            entries.append(Entry(name: n, crc: crc, size: UInt32(data.count), offset: UInt32(offset)))
            offset += UInt64(30 + n.count + data.count)
        }

        /// Adds a file by streaming it twice in 1 MB pieces (once for its CRC, which the header
        /// carries, once to copy), so a large recording never sits in memory.
        public func add(name: String, file: URL) throws {
            guard isSafe(name: name) else { throw Failure(message: "unsafe name \(name)") }
            let n = Array(name.utf8)
            var crc: UInt32 = 0
            var size: UInt64 = 0
            let reader = try FileHandle(forReadingFrom: file)
            defer { try? reader.close() }
            while let chunk = try reader.read(upToCount: 1 << 20), !chunk.isEmpty {
                crc = StoredZip.crc32(chunk, from: crc)
                size += UInt64(chunk.count)
            }
            try checkRoom(adding: Int(min(size, UInt64(UInt32.max))) + n.count + 30)
            try reader.seek(toOffset: 0)
            try handle.write(contentsOf: header(name: n, crc: crc, size: UInt32(size)))
            var copied: UInt64 = 0
            while let chunk = try reader.read(upToCount: 1 << 20), !chunk.isEmpty {
                try handle.write(contentsOf: chunk)
                copied += UInt64(chunk.count)
            }
            guard copied == size else { throw Failure(message: "\(file.lastPathComponent) changed while it was being added") }
            entries.append(Entry(name: n, crc: crc, size: UInt32(size), offset: UInt32(offset)))
            offset += UInt64(30 + n.count) + size
        }

        public func finish() throws {
            var dir = Data()
            for e in entries {
                put(UInt32(0x02014B50), into: &dir)
                put(UInt16(20), into: &dir)    // made by: MS-DOS, 2.0 (so unzip applies the default file mode)
                put(UInt16(20), into: &dir)
                put(UInt16(0x0800), into: &dir)
                put(UInt16(0), into: &dir)
                put(UInt16(0), into: &dir)
                put(UInt16(0x0021), into: &dir)
                put(e.crc, into: &dir)
                put(e.size, into: &dir)
                put(e.size, into: &dir)
                put(UInt16(e.name.count), into: &dir)
                put(UInt16(0), into: &dir)     // extra
                put(UInt16(0), into: &dir)     // comment
                put(UInt16(0), into: &dir)     // disk
                put(UInt16(0), into: &dir)     // internal attributes
                put(UInt32(0), into: &dir)     // external attributes
                put(e.offset, into: &dir)
                dir.append(contentsOf: e.name)
            }
            var end = Data()
            put(UInt32(0x06054B50), into: &end)
            put(UInt16(0), into: &end)
            put(UInt16(0), into: &end)
            put(UInt16(entries.count), into: &end)
            put(UInt16(entries.count), into: &end)
            put(UInt32(dir.count), into: &end)
            put(UInt32(offset), into: &end)
            put(UInt16(0), into: &end)
            try handle.write(contentsOf: dir)
            try handle.write(contentsOf: end)
            try handle.close()
            finished = true
        }
    }

    // MARK: Reader (stored entries only; what the writer makes)

    public struct Entry: Equatable, Sendable {
        public var name: String
        public var size: Int
        public var crc: UInt32
        fileprivate var dataOffset: Int
    }

    public static func entries(of archive: Data) throws -> [Entry] {
        let b = [UInt8](archive)
        func u16(_ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
        func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }
        guard b.count >= 22 else { throw Failure(message: "too short") }
        var eocd = -1
        var i = b.count - 22
        while i >= max(0, b.count - 22 - 65_535) {
            if u32(i) == 0x06054B50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw Failure(message: "no end of central directory") }
        let count = u16(eocd + 10), dirSize = u32(eocd + 12), dirOffset = u32(eocd + 16)
        guard dirOffset + dirSize <= eocd else { throw Failure(message: "central directory out of range") }
        var out: [Entry] = []
        var p = dirOffset
        for _ in 0..<count {
            guard p + 46 <= b.count, u32(p) == 0x02014B50 else { throw Failure(message: "bad central directory entry") }
            let method = u16(p + 10), crc = u32(p + 16), csize = u32(p + 20), size = u32(p + 24)
            let nlen = u16(p + 28), xlen = u16(p + 30), clen = u16(p + 32), local = u32(p + 42)
            guard method == 0, csize == size else { throw Failure(message: "only stored entries are read") }
            guard p + 46 + nlen <= b.count else { throw Failure(message: "name out of range") }
            let name = String(decoding: b[(p + 46)..<(p + 46 + nlen)], as: UTF8.self)
            guard isSafe(name: name) else { throw Failure(message: "unsafe name \(name)") }
            guard local + 30 <= b.count, u32(local) == 0x04034B50 else { throw Failure(message: "bad local header for \(name)") }
            let data = local + 30 + u16(local + 26) + u16(local + 28)
            guard data + size <= b.count else { throw Failure(message: "\(name) runs past the end") }
            out.append(Entry(name: name, size: size, crc: UInt32(crc), dataOffset: data))
            p += 46 + nlen + xlen + clen
        }
        return out
    }

    /// The bytes of one entry, its CRC checked.
    public static func data(of entry: Entry, in archive: Data) throws -> Data {
        let start = archive.startIndex + entry.dataOffset
        let d = archive.subdata(in: start..<(start + entry.size))
        guard crc32(d) == entry.crc else { throw Failure(message: "\(entry.name) fails its CRC") }
        return d
    }

    /// Unpacks every entry under `folder` (made if needed), the way the Mac script's `unzip` does,
    /// refusing any name that is not safe. Returns the entries' names.
    @discardableResult
    public static func extract(_ archive: Data, to folder: URL) throws -> [String] {
        let list = try entries(of: archive)
        let fm = FileManager.default
        for e in list {
            let target = folder.appendingPathComponent(e.name)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data(of: e, in: archive).write(to: target)
        }
        return list.map(\.name)
    }
}
