// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// Writes one tracker recording into its folder: `trace.jsonl` (afterglow-trace/1, slice "vio",
/// the lines VioTraceLines makes), `health.jsonl` (one small line per frame: the tracker's health
/// and counts of its feature tracks; not part of the trace format, so the replay tools ignore
/// it), and, only when images were opted into, `trace-cam0/<stamp>.pgm` (grayscale, reduced).
/// `trace-cam0` is the folder name `vioeval replay --images` looks for beside `trace.jsonl`.
///
/// Thread-safe: any thread calls the sample methods, one background queue writes. Bounded: the
/// queue's backlog is capped (lines past it are counted and dropped, never queued), a recording
/// stops writing at the rules' byte cap, and `status` says why a recording should end (size or
/// time) so the caller can stop it. Nothing here touches the network.
public final class TrackerRecordingWriter: @unchecked Sendable {
    public static let traceName = "trace.jsonl"
    public static let healthName = "health.jsonl"
    public static let imagesName = "trace-cam0"
    public static let metaName = "meta.json"
    /// Bytes waiting for the disk before new lines are dropped (counted) instead of queued.
    public static let maxBacklog = 32 << 20

    public struct Status: Sendable, Equatable {
        public var bytes: Int64
        public var seconds: Double
        public var frames: Int
        public var imuSamples: Int
        public var imageFiles: Int
        public var droppedLines: Int
        /// Set once the recording has reached a cap; the caller should `finish` it.
        public var mustStop: TrackerRecordingRules.StopReason?
        public var failed: Bool
    }

    public let images: Bool
    public let folder: URL
    private let log: @Sendable (String) -> Void
    private let queue = DispatchQueue(label: "afterglow.trackerrecording", qos: .utility)
    private let lock = NSLock()
    private var meta: RecordingMeta
    private var trace: FileHandle?
    private var health: FileHandle?
    private var imageFolder: URL?
    private var started = false
    private var finished = false
    private var backlog = 0
    private var bytes: Int64 = 0
    private var firstNs: Int64?
    private var lastNs: Int64 = 0
    private var frames = 0, imuSamples = 0, imageFiles = 0, dropped = 0
    private var mustStop: TrackerRecordingRules.StopReason?
    private var failed = false

    public init(folder: URL, images: Bool, meta: RecordingMeta, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.folder = folder
        self.images = images
        self.meta = meta
        self.meta.imagesIncluded = images
        self.log = log
    }

    /// Opens the files and writes the header, at the first frame, once the platform has reported
    /// the camera. Samples before it are not recorded.
    public func begin(device: String, camera: ReportedCamera) {
        lock.lock()
        guard !started, !finished else { lock.unlock(); return }
        started = true
        lock.unlock()
        let header = VioTraceLines.header(device: TrackerRecordingRules.sanitizedModel(device), scenario: "phone", camera: camera)
        let images = images
        queue.sync { [self] in
            do {
                let fm = FileManager.default
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                let traceURL = folder.appendingPathComponent(Self.traceName), healthURL = folder.appendingPathComponent(Self.healthName)
                fm.createFile(atPath: traceURL.path, contents: nil)
                fm.createFile(atPath: healthURL.path, contents: nil)
                let t = try FileHandle(forWritingTo: traceURL)
                try t.write(contentsOf: Data(header.utf8))
                trace = t
                health = try FileHandle(forWritingTo: healthURL)
                if images {
                    let f = folder.appendingPathComponent(Self.imagesName, isDirectory: true)
                    try fm.createDirectory(at: f, withIntermediateDirectories: true)
                    imageFolder = f
                }
                lock.lock(); bytes += Int64(header.utf8.count); lock.unlock()
                log("[VIO] Recording the tracker's input to \(folder.lastPathComponent)\(images ? " with grayscale images" : ", no images")")
            } catch {
                lock.lock(); failed = true; mustStop = .failed; lock.unlock()
                log("[VIO] Tracker recording could not start: \(error.localizedDescription)")
            }
        }
    }

    public func imu(_ s: PairedImuSample) {
        guard isOpen else { return }
        lock.lock()
        imuSamples += 1
        // The time cap is also checked here, so a recording whose frames stopped arriving still ends.
        if firstNs != nil, mustStop == nil,
           let reason = TrackerRecordingRules.stopReason(bytes: bytes, seconds: Double(s.tNs - (firstNs ?? s.tNs)) * 1e-9, images: images) { mustStop = reason }
        lock.unlock()
        append(VioTraceLines.imu(s), to: .trace)
    }

    public func frame(tNs: Int64, exposureNs: Int64) {
        guard isOpen else { return }
        lock.lock()
        if firstNs == nil { firstNs = tNs }
        lastNs = tNs
        frames += 1
        let seconds = Double(tNs - (firstNs ?? tNs)) * 1e-9
        if mustStop == nil, let reason = TrackerRecordingRules.stopReason(bytes: bytes, seconds: seconds, images: images) { mustStop = reason }
        lock.unlock()
        append(VioTraceLines.frame(tNs: tNs, exposureNs: exposureNs, points: []), to: .trace)
    }

    public func thermal(tNs: Int64, level: Int) { if isOpen { append(VioTraceLines.thermal(tNs: tNs, level: level), to: .trace) } }
    public func cost(tNs: Int64, ns: Int64) { if isOpen { append(VioTraceLines.cost(tNs: tNs, ns: ns), to: .trace) } }

    /// The tracker's state at a frame: its health word, the feature tracks it held and how many of
    /// them were followed from the image before (counts only), and which pose was shown (3 or 6).
    public func health(tNs: Int64, health word: String, features: Int, tracked: Int, shownDoF: Int) {
        guard isOpen else { return }
        let w = word.filter { $0.isLetter || $0.isNumber }
        append("{\"t\":\(tNs),\"health\":\"\(w)\",\"features\":\(max(features, 0)),\"tracked\":\(max(tracked, 0)),\"dof\":\(shownDoF)}\n", to: .health)
    }

    /// One frame's grayscale image, already reduced; written only when images were opted into.
    public func luma(tNs: Int64, width: Int, height: Int, bytes pixels: [UInt8]) {
        guard images, isOpen, reserve(pixels.count) else { return }
        queue.async { [self] in
            defer { release(pixels.count) }
            guard let imageFolder, admit(pixels.count + 16) else { return }
            let data = Data(LumaExport.pgm(width: width, height: height, pixels: pixels))
            do {
                try data.write(to: imageFolder.appendingPathComponent("\(tNs).pgm"))
                lock.lock(); imageFiles += 1; lock.unlock()
            } catch { writeFailed(error) }
        }
    }

    public var status: Status {
        lock.lock(); defer { lock.unlock() }
        let seconds = firstNs.map { Double(lastNs - $0) * 1e-9 } ?? 0
        return Status(bytes: bytes, seconds: seconds, frames: frames, imuSamples: imuSamples, imageFiles: imageFiles,
                      droppedLines: dropped, mustStop: mustStop, failed: failed)
    }

    /// Ends the recording: closes the files and writes `meta.json` (waits for the writer queue,
    /// so what `status` and the folder say afterwards is final).
    @discardableResult
    public func finish(reason: TrackerRecordingRules.StopReason) -> RecordingMeta {
        lock.lock()
        let already = finished
        finished = true
        let why = mustStop ?? reason
        lock.unlock()
        queue.sync { [self] in
            guard !already else { return }
            try? trace?.close(); trace = nil
            try? health?.close(); health = nil
            lock.lock()
            meta.durationSeconds = firstNs.map { Double(lastNs - $0) * 1e-9 } ?? 0
            meta.frames = frames
            meta.imuSamples = imuSamples
            meta.imageCount = imageFiles
            meta.stoppedBecause = (failed ? TrackerRecordingRules.StopReason.failed : why).rawValue
            let summary = "\(frames) frames, \(imuSamples) IMU samples, \(imageFiles) images, \(dropped) dropped"
            lock.unlock()
            if let data = try? JSONEncoder().encode(meta) {
                try? data.write(to: folder.appendingPathComponent(Self.metaName))
            }
            log("[VIO] Tracker recording \(folder.lastPathComponent) closed (\(why.rawValue)): \(summary)")
        }
        lock.lock(); defer { lock.unlock() }
        return meta
    }

    // MARK: Internals

    private enum Stream { case trace, health }

    private var isOpen: Bool {
        lock.lock(); defer { lock.unlock() }
        return started && !finished && !failed
    }

    private func append(_ line: String, to stream: Stream) {
        let size = line.utf8.count
        guard reserve(size) else { return }
        queue.async { [self] in
            defer { release(size) }
            guard admit(size) else { return }
            let handle = stream == .trace ? trace : health
            do { try handle?.write(contentsOf: Data(line.utf8)) } catch { writeFailed(error) }
        }
    }

    /// A write that did not reach the disk (full, or the file went away): the recording ends as
    /// failed, so the switch goes off and the person is not left recording into nothing.
    private func writeFailed(_ error: Error) {
        lock.lock()
        let first = !failed
        failed = true
        mustStop = .failed
        lock.unlock()
        if first { log("[VIO] Tracker recording stopped: a write failed (\(error.localizedDescription))") }
    }

    private func reserve(_ size: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard backlog + size <= Self.maxBacklog else { dropped += 1; return false }
        backlog += size
        return true
    }

    private func release(_ size: Int) { lock.lock(); backlog -= size; lock.unlock() }

    /// On the writer queue: false once the byte cap is reached (the recording then must stop).
    private func admit(_ size: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if bytes + Int64(size) > TrackerRecordingRules.maxSessionBytes {
            if mustStop == nil { mustStop = .sizeCap }
            dropped += 1
            return false
        }
        bytes += Int64(size)
        return true
    }
}
