import AfterglowPoseSeam
import Foundation

/// Debug only: records what the own tracker is fed (afterglow-trace/1, slice "vio") to
/// Documents/VioTraces, to replay and score off the phone (core/vio, `vioeval`). Off unless the
/// launch option `vioTrace 1` is given; never uploaded. By default no pixels at all: frame stamps,
/// exposure, raw motion samples, thermal level, measured cost and what the platform reported about
/// the camera. With `vioTracePixels 1` as well, each frame's 8-bit luma at the tracker's working
/// size goes beside it as PGM files; that is a separate, explicit choice because it is imagery of
/// the room.
final class VioTraceRecorder: @unchecked Sendable {
    /// The width the luma is brought down to (a whole-number reduction), the tracker's working
    /// size; a choice of this recorder, not a property of any phone.
    static let pixelMaxWidth = 640
    /// Bytes waiting for the disk before new lines are dropped (counted) instead of queued.
    static let maxBacklog = 32 << 20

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
            if (try? Data(LumaExport.pgm(width: width, height: height, pixels: bytes)).write(to: file)) != nil {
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
            guard let handle else { return }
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
