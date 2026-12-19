import AfterglowPoseSeam
import Foundation

/// Debug only: records what the own tracker is fed (afterglow-trace/1, slice "vio") to
/// Documents/VioTraces, to replay and score off the phone (core/vio, `vioeval`). Off unless the
/// launch option `vioTrace 1` is given; never uploaded. By default no pixels at all: frame stamps,
/// exposure, raw motion samples, thermal level, measured cost and what the platform reported about
/// the camera. With `vioTracePixels 1` as well, each frame's 8-bit luma at the tracker's working
/// size goes beside it as PGM files; that is a separate, explicit choice because it is imagery of
/// the room. The folder is kept out of the phone's backups (as HandTraces is): a trace holds the
/// wearer's head path and, with pixels, images of the room; it is copied off on purpose. Disk use
/// is bounded: one recording stops at `maxSessionBytes`, and older recordings are deleted at the
/// start of a new one to keep the folder under `maxFolderBytes`.
final class VioTraceRecorder: @unchecked Sendable {
    /// The width the luma is brought down to (a whole-number reduction), the tracker's working
    /// size; a choice of this recorder, not a property of any phone.
    static let pixelMaxWidth = 640
    /// Bytes waiting for the disk before new lines are dropped (counted) instead of queued.
    static let maxBacklog = 32 << 20
    /// One recording stops writing (counted, logged once) past this many bytes: with pixels at
    /// 640x480 and 60 fps that is about a minute.
    static let maxSessionBytes: Int64 = 1 << 30
    /// Older recordings are deleted, oldest first, so that the folder holds at most this much
    /// before a new recording starts.
    static let maxFolderBytes: Int64 = 3 << 30

    let pixels: Bool
    private let writer = DispatchQueue(label: "afterglow.viotrace", qos: .utility)
    private var handle: FileHandle?
    private var pixelDirectory: URL?
    private var url: URL?
    private var started = false
    private var backlog = 0
    private let lock = NSLock()
    private(set) var lines = 0
    private(set) var droppedLines = 0
    private(set) var pixelFiles = 0
    private var writtenBytes: Int64 = 0
    private var full = false

    init(pixels: Bool) {
        self.pixels = pixels
    }

    /// Opens the file and writes the header at the first frame, once the platform has reported
    /// the camera. Samples before it are not recorded.
    func begin(device: String, camera: ReportedCamera) {
        guard !started else { return }
        started = true
        let stamp = Self.fileStamp()
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let folder = documents.appendingPathComponent("VioTraces", isDirectory: true)
        let file = folder.appendingPathComponent("vio-\(stamp).jsonl")
        let header = VioTraceLines.header(device: device, scenario: "phone", camera: camera)
        let pixelFolder = pixels ? folder.appendingPathComponent("vio-\(stamp)-cam0", isDirectory: true) : nil
        writer.async { [self] in
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                Self.excludeFromBackup(folder)
                let trimmed = Self.trim(folder, keepUnder: Self.maxFolderBytes - Self.maxSessionBytes)
                if trimmed > 0 { log("[VIO] Deleted \(trimmed) older trace file(s) to keep VioTraces under its cap") }
                if let pixelFolder { try FileManager.default.createDirectory(at: pixelFolder, withIntermediateDirectories: true) }
                FileManager.default.createFile(atPath: file.path, contents: nil)
                let h = try FileHandle(forWritingTo: file)
                try h.write(contentsOf: Data(header.utf8))
                handle = h
                url = file
                pixelDirectory = pixelFolder
                log("[VIO] Recording the tracker's input to \(file.lastPathComponent)\(pixelFolder != nil ? " with luma images" : ", no pixels")")
            } catch {
                log("[VIO] Trace recording could not start: \(error.localizedDescription)")
            }
        }
    }

    func imu(_ s: PairedImuSample) { if started { append(VioTraceLines.imu(s)) } }
    func frame(tNs: Int64, exposureNs: Int64, points: [TrackedPoint]) {
        if started { append(VioTraceLines.frame(tNs: tNs, exposureNs: exposureNs, points: points)) }
    }
    func thermal(tNs: Int64, level: Int) { if started { append(VioTraceLines.thermal(tNs: tNs, level: level)) } }
    func cost(tNs: Int64, ns: Int64) { if started { append(VioTraceLines.cost(tNs: tNs, ns: ns)) } }

    /// The luma of one frame, already reduced (LumaExport), when pixels were asked for.
    func luma(tNs: Int64, width: Int, height: Int, bytes: [UInt8]) {
        guard pixels, started, reserve(bytes.count) else { return }
        writer.async { [self] in
            defer { release(bytes.count) }
            guard let pixelDirectory else { return }
            let file = pixelDirectory.appendingPathComponent("\(tNs).pgm")
            let data = Data(LumaExport.pgm(width: width, height: height, pixels: bytes))
            guard admit(data.count) else { return }
            if (try? data.write(to: file)) != nil {
                lock.lock(); pixelFiles += 1; lock.unlock()
            }
        }
    }

    func finish() {
        writer.async { [self] in
            try? handle?.close()
            handle = nil
            lock.lock()
            let summary = "\(lines) lines, \(droppedLines) dropped, \(pixelFiles) luma images"
            lock.unlock()
            if let url { log("[VIO] Trace \(url.lastPathComponent) closed: \(summary)") }
        }
    }

    private func append(_ line: String) {
        let size = line.utf8.count
        guard reserve(size) else { return }
        writer.async { [self] in
            defer { release(size) }
            guard let handle, admit(size) else { return }
            if (try? handle.write(contentsOf: Data(line.utf8))) != nil {
                lock.lock(); lines += 1; lock.unlock()
            }
        }
    }

    private func reserve(_ size: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard backlog + size <= Self.maxBacklog else { droppedLines += 1; return false }
        backlog += size
        return true
    }

    /// On the writer queue: false once the recording has reached its cap (logged once).
    private func admit(_ size: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if full || writtenBytes + Int64(size) > Self.maxSessionBytes {
            if !full { full = true; log("[VIO] Trace reached \(Self.maxSessionBytes >> 20) MB: recording stopped, the rest of the session is not written") }
            droppedLines += 1
            return false
        }
        writtenBytes += Int64(size)
        return true
    }

    private static func excludeFromBackup(_ folder: URL) {
        var url = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    /// Deletes the oldest entries of the folder (by name: the stamp sorts by time) until what is
    /// left is under `limit` bytes. Returns how many entries went.
    private static func trim(_ folder: URL, keepUnder limit: Int64) -> Int {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return 0 }
        func size(_ url: URL) -> Int64 {
            guard let walk = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else {
                return Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
            var total = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            for case let f as URL in walk { total += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
            return total
        }
        let traces = entries.filter { $0.lastPathComponent.hasPrefix("vio-") }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var sizes = traces.map(size)
        var total = sizes.reduce(0, +), removed = 0, i = 0
        while total > limit && i < traces.count {
            if (try? fm.removeItem(at: traces[i])) != nil { total -= sizes[i]; removed += 1 }
            sizes[i] = 0
            i += 1
        }
        return removed
    }

    private func release(_ size: Int) {
        lock.lock(); backlog -= size; lock.unlock()
    }

    private static func fileStamp() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: Date())
    }
}
