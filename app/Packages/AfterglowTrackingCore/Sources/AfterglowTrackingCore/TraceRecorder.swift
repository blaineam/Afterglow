import Foundation
import simd

// The device recorder's core: takes what the detector gave the solver (landmarks and poses, never
// an image: the API has no pixel type to take) and writes it as `afterglow-trace/1` on a queue of
// its own. The app's `HandRecorder` wraps this with the phone-specific parts (thermal state,
// buttons, Settings). Foundation only, no clocks: every time is a caller-given trace time, so it
// is tested under plain `swift test`.
//
// Hot path (the hands queue): `record` does a counter check, one `TraceFrame.capture` (quantizing
// the landmarks; the scene depth is what the solver was already answered, logged by `RecordingDepthGrid`) and an async hop. Encoding to text and the file
// writes happen on the recorder's serial queue. At most `maxPendingFrames` results wait there; one
// more is dropped, counted, and the count is written into the trace as a `drops` line before the
// next result that does get written. It never blocks the caller.

public struct TraceRecorderLimits: Sendable, Equatable {
    /// A file is closed and a new part started past this size or this much capture time.
    public var maxFileBytes: Int64
    public var maxFileSeconds: Double
    /// The folder's budget for all traces: the oldest are deleted when a new part starts, so the folder stays within it
    /// (the other files get `maxTotalBytes - maxFileBytes`, the part being written the rest).
    public var maxTotalBytes: Int64
    /// Results allowed to wait for the writer (3.2 s at 20 Hz).
    public var maxPendingFrames: Int
    /// Force the file to disk every this many seconds of capture time.
    public var flushEverySeconds: Double

    public init(maxFileBytes: Int64 = 24 << 20, maxFileSeconds: Double = 900, maxTotalBytes: Int64 = 200 << 20,
                maxPendingFrames: Int = 64, flushEverySeconds: Double = 5) {
        self.maxFileBytes = maxFileBytes
        self.maxFileSeconds = maxFileSeconds
        self.maxTotalBytes = maxTotalBytes
        self.maxPendingFrames = maxPendingFrames
        self.flushEverySeconds = flushEverySeconds
    }
}

/// What the header of every part says that the frames do not.
public struct TraceRecorderInfo: Sendable, Equatable {
    public var device: String
    public var cameraSource: String
    public var detectorHz: Double
    public var appCommit: String
    public var appBuild: String
    public var pinchStartResults: Int
    /// Whether the solver was reset when this session started (the app does), so the first part replays from a new solver. False if it was
    /// already running: then no part is exactly replayable and every header says so.
    public var solverStartedFresh: Bool
    public init(device: String, cameraSource: String, detectorHz: Double, appCommit: String = "", appBuild: String = "", pinchStartResults: Int = 3,
                solverStartedFresh: Bool = true) {
        self.solverStartedFresh = solverStartedFresh
        self.device = device
        self.cameraSource = cameraSource
        self.detectorHz = detectorHz
        self.appCommit = appCommit
        self.appBuild = appBuild
        self.pinchStartResults = pinchStartResults
    }
}

public struct TraceRecorderStats: Sendable, Equatable {
    /// Results written to a file, and labels.
    public var framesWritten = 0
    public var labelsWritten = 0
    /// Results dropped because the writer's queue was full (counted in the trace too).
    public var framesDropped = 0
    /// Results lost after the file failed (disk full, folder gone): the recorder stops writing and says why in `failure`.
    public var framesLost = 0
    public var bytesWritten: Int64 = 0
    /// Labels that never reached a file: pressed before any result and the session ended without one, or after the file failed.
    public var labelsDropped = 0
    /// Files started, and their names; and the older traces deleted to keep the folder in its budget.
    public var parts = 0
    public var files: [String] = []
    public var trimmed: [String] = []
    public var failure: String?
    public init() {}
}

public final class TraceRecorder: @unchecked Sendable {
    private struct Geometry: Equatable, Sendable {
        var width: Int, height: Int
        var focal: SIMD2<Float>, principal: SIMD2<Float>
    }
    private enum Item: Sendable {
        case frame(TraceFrame, Geometry)
        case label(TraceLabel)
    }

    private let directory: URL
    private let stem: String
    private let info: TraceRecorderInfo
    private let limits: TraceRecorderLimits
    private let queue: DispatchQueue
    private let onFailure: (@Sendable (String) -> Void)?
    private let onTrim: (@Sendable ([String]) -> Void)?

    // Shared between the caller's thread and the writer's queue.
    private let lock = NSLock()
    private var pending = 0
    private var stopped = false
    private var unreportedDrops = 0
    private var shared = TraceRecorderStats()

    // The writer's queue only.
    private var writer: TraceWriter?
    private var geometry: Geometry?
    private var part = 0
    private var partStartMicros: Int64 = 0
    private var lastFlushMicros: Int64 = 0
    private var lastMicros: Int64 = 0
    private var countedBytes: Int64 = 0
    private var early: [TraceLabel] = []
    private var failed = false
    private var finished = false

    /// `stem` names the session's files (see `TraceStore.fileStem`). A folder is created when the first result arrives.
    public init(directory: URL, stem: String, info: TraceRecorderInfo, limits: TraceRecorderLimits = TraceRecorderLimits(),
                queue: DispatchQueue = DispatchQueue(label: "afterglow.trackrec", qos: .utility), onFailure: (@Sendable (String) -> Void)? = nil,
                onTrim: (@Sendable ([String]) -> Void)? = nil) {
        self.onTrim = onTrim
        self.directory = directory
        self.stem = stem
        self.info = info
        self.limits = limits
        self.queue = queue
        self.onFailure = onFailure
    }

    public var stats: TraceRecorderStats {
        lock.lock(); defer { lock.unlock() }
        return shared
    }

    public var isFailed: Bool { stats.failure != nil }

    /// Offers one detector result. Never blocks. `seen` is what the solver was given, `fused` what it produced after it (read at
    /// `arrivalTime`); both are copied before this returns, so the caller may go on.
    public func record(_ seen: [RawHand], frame: FrameContext, arrivalTime: Double, trackingState: String, thermalState: String,
                       fused: [(slot: Int, state: TrackedHandState)], shownAt: Double? = nil) {
        lock.lock()
        // Stopped, or the file failed (disk full, folder gone): nothing more is captured, so a dead recording costs the caller nothing.
        if stopped || shared.failure != nil { lock.unlock(); return }
        if pending >= limits.maxPendingFrames {
            shared.framesDropped += 1
            unreportedDrops += 1
            lock.unlock()
            return
        }
        pending += 1
        lock.unlock()
        var captured = TraceFrame.capture(seen, frame: frame, arrivalTime: arrivalTime, trackingState: trackingState, thermalState: thermalState)
        captured.fused = fused.map { TraceFused(slot: $0.slot, state: $0.state) }
        captured.shownMicros = shownAt.map(TraceFixed.micros).flatMap { $0 == captured.arrivalMicros ? nil : $0 }
        let geometry = Geometry(width: frame.width, height: frame.height,
                                focal: TraceFixed.quantize(frame.focalLength, 2), principal: TraceFixed.quantize(frame.principalPoint, 2))
        let item = Item.frame(captured, geometry)
        queue.async { [self] in process(item) }
    }

    /// An owner label. Labels are never dropped (a few a minute); one before the first result waits for the file.
    public func label(_ label: TraceLabel) {
        lock.lock()
        if stopped { lock.unlock(); return }
        lock.unlock()
        queue.async { [self] in process(.label(label)) }
    }

    /// Ends the session: everything already offered is written, a final `drops` note if any, and the file closed. Blocks until done
    /// (tests, and the app's quit); the app's own stops use `finish`, which does not make the caller wait on the disk.
    public func stop() {
        markStopped()
        queue.sync { [self] in closeOut() }
    }

    /// The same, without waiting: returns at once, the work (queued results, the file's final sync) runs on the recorder's queue, and
    /// `completion` runs there when the file is closed. Results and labels offered after this are ignored.
    public func finish(completion: (@Sendable () -> Void)? = nil) {
        markStopped()
        queue.async { [self] in
            closeOut()
            completion?()
        }
    }

    private func markStopped() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    /// On the writer's queue, after everything offered before the stop: close the file. Whatever a record or label call that passed its
    /// stopped check just before the stop still queues behind this finds `finished` set and is ignored, so no file is opened after it.
    private func closeOut() {
        finished = true
        if let writer, !failed {
            lock.lock(); let n = unreportedDrops; unreportedDrops = 0; lock.unlock()
            if n > 0 { try? writer.appendDrops(n, micros: lastMicros) }
            try? writer.close()
            account(writer)
        }
        if !early.isEmpty {
            lock.lock(); shared.labelsDropped += early.count; lock.unlock()
            early.removeAll()
        }
        writer = nil
    }

    // MARK: the writer's queue

    private func process(_ item: Item) {
        defer {
            if case .frame = item { lock.lock(); pending -= 1; lock.unlock() }
        }
        if finished { return }
        if failed {
            lock.lock()
            if case .frame = item { shared.framesLost += 1 } else { shared.labelsDropped += 1 }
            lock.unlock()
            return
        }
        do {
            switch item {
            case .label(let label):
                if let writer {
                    try writer.append(label)
                    lock.lock(); shared.labelsWritten += 1; lock.unlock()
                } else {
                    early.append(label)
                }
            case .frame(let frame, let g):
                if writer == nil || geometry != g || rotationDue(at: frame.captureMicros) { try openPart(for: frame, geometry: g) }
                guard let writer else { return }
                lock.lock(); let n = unreportedDrops; unreportedDrops = 0; lock.unlock()
                if n > 0 { try writer.appendDrops(n, micros: frame.captureMicros) }
                try writer.append(frame)
                lastMicros = frame.captureMicros
                if frame.captureMicros - lastFlushMicros >= TraceFixed.micros(limits.flushEverySeconds) {
                    try writer.flush()
                    lastFlushMicros = frame.captureMicros
                }
                account(writer)
                lock.lock(); shared.framesWritten += 1; lock.unlock()
            }
        } catch {
            fail("\(error.localizedDescription)", item: item)
        }
    }

    private func rotationDue(at micros: Int64) -> Bool {
        guard let writer else { return true }
        return writer.bytesWritten >= limits.maxFileBytes || micros - partStartMicros >= TraceFixed.micros(limits.maxFileSeconds)
    }

    private func account(_ writer: TraceWriter) {
        lock.lock()
        shared.bytesWritten += writer.bytesWritten - countedBytes
        lock.unlock()
        countedBytes = writer.bytesWritten
    }

    private func openPart(for frame: TraceFrame, geometry g: Geometry) throws {
        if let old = writer {
            lock.lock(); let n = unreportedDrops; unreportedDrops = 0; lock.unlock()
            if n > 0 { try? old.appendDrops(n, micros: lastMicros) }
            try old.close()
            account(old)
            writer = nil
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // The next part number whose file is not there: two sessions that begin in the same second (a quick off and on) share a stem,
        // and the second must never replace the first one's file.
        var name: String
        repeat {
            part += 1
            name = TraceStore.fileName(stem: stem, part: part)
        } while FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path)
        lock.lock(); let firstPart = shared.parts == 0; lock.unlock()
        let header = TraceHeader(device: info.device, cameraSource: info.cameraSource, width: g.width, height: g.height, focalLength: g.focal,
                                 principalPoint: g.principal, detectorHz: info.detectorHz, appCommit: info.appCommit, appBuild: info.appBuild,
                                 pinchStartResults: info.pinchStartResults, solverFresh: info.solverStartedFresh && firstPart)
        let opened = try TraceWriter(url: directory.appendingPathComponent(name), header: header)
        writer = opened
        geometry = g
        partStartMicros = frame.captureMicros
        lastFlushMicros = frame.captureMicros
        countedBytes = 0
        account(opened)
        lock.lock(); shared.parts += 1; shared.files.append(name); lock.unlock()
        // Room for the part being written: the others stay within what is left of the budget.
        let removed = TraceStore.trim(in: directory, budget: limits.maxTotalBytes - limits.maxFileBytes, keeping: [name])
        if !removed.isEmpty {
            lock.lock(); shared.trimmed += removed; lock.unlock()
            onTrim?(removed)
        }
        for label in early { try opened.append(label); lock.lock(); shared.labelsWritten += 1; lock.unlock() }
        early.removeAll()
    }

    private func fail(_ reason: String, item: Item) {
        failed = true
        try? writer?.close()
        writer = nil
        lock.lock()
        shared.failure = reason
        if case .frame = item { shared.framesLost += 1 }
        lock.unlock()
        onFailure?(reason)
    }
}

/// What the solver is given while a recording is running, so the file replays as exactly what the
/// solver did: the detector's numbers rounded to what the file stores (landmarks to 0.1 px, confidences to 1/100,
/// the pose to 0.1 mm, times to the microsecond, scene depth to the millimetre). The rounding is far below the
/// detector's own noise (jitter is whole pixels), and it applies only while recording; without it, a replay of a
/// recording would differ from the live output by those roundings and `handeval replay` would flag every frame.
public enum TraceInput {
    public static func quantized(_ seen: [RawHand], frame: FrameContext) -> (seen: [RawHand], frame: FrameContext) {
        let hands = seen.map { raw in
            RawHand(landmarks: raw.landmarks.map { TraceFixed.quantize($0, 1) }, confidences: raw.confidences.map { TraceFixed.quantize($0, 2) },
                    confidence: TraceFixed.quantize(raw.confidence, 2), chirality: raw.chirality)
        }
        var c = frame
        c.timestamp = time(frame.timestamp)
        c.focalLength = TraceFixed.quantize(frame.focalLength, 2)
        c.principalPoint = TraceFixed.quantize(frame.principalPoint, 2)
        let m = frame.cameraToWorld
        func q(_ v: SIMD4<Float>) -> SIMD4<Float> { SIMD4(TraceFixed.quantize(v.x, 4), TraceFixed.quantize(v.y, 4), TraceFixed.quantize(v.z, 4), TraceFixed.quantize(v.w, 4)) }
        c.cameraToWorld = simd_float4x4(q(m.columns.0), q(m.columns.1), q(m.columns.2), q(m.columns.3))
        // The scene depth is read to the millimetre and every question the solver asks of it is logged, so the recorder stores exactly
        // what the solver was told (see `RecordingDepthGrid`).
        if let depth = frame.depth { c.depth = RecordingDepthGrid(base: depth) }
        return (hands, c)
    }

    /// A time as the file stores it (whole microseconds).
    public static func time(_ seconds: Double) -> Double { Double(TraceFixed.micros(seconds)) / 1_000_000 }
}
