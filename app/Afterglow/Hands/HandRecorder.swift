import Foundation
import QuartzCore
import AfterglowTrackingCore

/// One hand-trace recording session: what `HandTracker.process` gives the solver and what the solver
/// made of it, written as `afterglow-trace/1` (docs/plans/hand-tracking.md, item 7 and 8). Landmarks,
/// confidences, chirality, the camera pose and intrinsics, the scene depth the solver read, thermal
/// and tracking state, and the fused hands; NO PIXELS: this class takes only the package's own
/// `RawHand` and `FrameContext` (landmarks and numbers) and has no pixel-buffer, image or image-data
/// parameter anywhere, so a camera image cannot reach a file through it.
///
/// Called on the hands queue, so it never blocks: the package's `TraceRecorder` does the encoding
/// and file writes on a queue of its own, holds at most 64 results, drops and counts any more, and
/// writes the count into the file. The owner's pinch labels (`pinchPressed`) are written with the
/// same clock as the frames. Logs [TrackRec].
final class HandRecorder: @unchecked Sendable {
    struct Status: Equatable {
        var seconds: Double
        var results: Int
        var dropped: Int
        var lost: Int
        var pinching: Bool
        var failure: String?
        var parts: Int
        /// Label presses so far (0 after a while means the label input is not reaching the app).
        var labels: Int
    }

    let directory: URL
    let core: TraceRecorder
    private let clock: @Sendable () -> Double
    private let lock = NSLock()
    private var labeler: PinchLabeler
    private let startedAt: Double
    private var tapMicros = 0.0, tapMaxMicros = 0.0, taps = 0
    private var stopped = false
    private var labelPresses = 0

    /// The device's model identifier ("iPhone17,1"), for the header and the file name.
    static var deviceModel: String {
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        var bytes = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.machine", &bytes, &size, nil, 0)
        let name = String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return name.isEmpty ? "unknown" : name
    }

    /// `clock` is the capture clock: seconds since boot, the base of ARKit's and AVFoundation's frame timestamps and of
    /// `CACurrentMediaTime()`. Tests pass their own.
    init(directory: URL, source: String, hertz: Int, pinchStartResults: Int, stamp: String, device: String = HandRecorder.deviceModel,
         limits: TraceRecorderLimits = TraceRecorderLimits(), queue: DispatchQueue = DispatchQueue(label: "afterglow.trackrec", qos: .utility),
         clock: @escaping @Sendable () -> Double = { CACurrentMediaTime() }, onFailure: (@Sendable (String) -> Void)? = nil) {
        self.directory = directory
        self.clock = clock
        Self.prepare(directory)
        startedAt = clock()
        labeler = PinchLabeler()
        let info = Bundle.main.infoDictionary
        let build = (info?["CFBundleVersion"] as? String) ?? ""
        let version = (info?["CFBundleShortVersionString"] as? String) ?? ""
        core = TraceRecorder(directory: directory, stem: TraceStore.fileStem(stamp: stamp, device: device, source: source),
                             info: TraceRecorderInfo(device: device, cameraSource: source, detectorHz: Double(hertz), appCommit: "",
                                                     appBuild: version.isEmpty ? build : "\(version) (\(build))", pinchStartResults: pinchStartResults,
                                                     solverStartedFresh: true),   // `HandTracker.recorder`'s setter resets the solver
                             limits: limits, queue: queue, onFailure: { reason in
            log("[TrackRec] Writing stopped: \(reason)")
            onFailure?(reason)
        }, onTrim: { names in
            log("[TrackRec] The folder is at its cap: deleted the oldest trace file(s) \(names.joined(separator: ", "))")
        })
        log("[TrackRec] Recording hand traces (landmarks and poses only, no images) to \(directory.path)/\(TraceStore.fileStem(stamp: stamp, device: device, source: source))-pNN.jsonl")
    }

    /// The rounding the file stores, applied to what the solver is given while recording, so the file replays as exactly what the solver did.
    func solverInput(_ seen: [RawHand], frame: FrameContext) -> (seen: [RawHand], frame: FrameContext) {
        TraceInput.quantized(seen, frame: frame)
    }

    /// The time to read the solver's output at and to record as the result's arrival, on the capture clock, rounded as the file stores it.
    func arrivalTime() -> Double { TraceInput.time(clock()) }

    /// Hands queue, after `solver.ingest`: the result and what the solver made of it. `shownAt` is the time the solver was told the hands
    /// were last drawn for, as the file stores it (`TraceInput.time`).
    func tap(seen: [RawHand], frame: FrameContext, arrival: Double, fused: [(slot: Int, state: TrackedHandState)], trackingState: String, shownAt: Double? = nil) {
        let t0 = clock()
        core.record(seen, frame: frame, arrivalTime: arrival, trackingState: trackingState, thermalState: ThermalLog.name(ProcessInfo.processInfo.thermalState), fused: fused, shownAt: shownAt)
        let micros = (clock() - t0) * 1_000_000
        lock.lock()
        tapMicros += micros
        tapMaxMicros = max(tapMaxMicros, micros)
        taps += 1
        lock.unlock()
    }

    /// A press of the owner's label input (volume button, key, controller button) at `time` on the capture clock: toggles "pinching now".
    func pinchPressed(at time: Double? = nil) {
        let t = time ?? clock()
        lock.lock()
        let label = stopped ? nil : labeler.press(at: t)
        if label != nil { labelPresses += 1 }
        lock.unlock()
        if let label {
            core.label(label)
            log("[TrackRec] Label \(label.event.rawValue) at \(String(format: "%.3f", label.time))")
        }
    }

    var pinching: Bool { lock.lock(); defer { lock.unlock() }; return labeler.pinching }

    var status: Status {
        let s = core.stats
        lock.lock(); defer { lock.unlock() }
        return Status(seconds: clock() - startedAt, results: s.framesWritten, dropped: s.framesDropped, lost: s.framesLost,
                      pinching: labeler.pinching, failure: s.failure, parts: s.parts, labels: labelPresses)
    }

    /// The file being written (the newest part), for a delete that must spare it.
    var currentFile: String? { core.stats.files.last }

    /// Ends the session and waits for the file to be closed (tests, and where blocking is fine): see `finish`.
    func stop() {
        let done = DispatchSemaphore(value: 0)
        finish { done.signal() }
        done.wait()
    }

    /// Ends the session without waiting on the disk: a pinch left open is ended, everything queued is written and the file closed on the
    /// recorder's own queue, and `completion` runs there afterwards. Logs the cost it measured. Safe to call from the main thread.
    func finish(completion: (@Sendable () -> Void)? = nil) {
        lock.lock()
        if stopped { lock.unlock(); completion?(); return }
        stopped = true
        let closing = labeler.finish(at: clock())
        let count = taps, avg = taps == 0 ? 0 : tapMicros / Double(taps), worst = tapMaxMicros
        lock.unlock()
        if let closing { core.label(closing) }
        let core = self.core
        core.finish {
            let s = core.stats
            // Line by line: as one expression a busy machine's compiler gave up on its types.
            var line = "[TrackRec] Stopped: \(s.framesWritten) results, \(s.labelsWritten) labels, \(s.framesDropped) dropped, \(s.framesLost) lost, \(s.bytesWritten / 1024) KB in \(s.parts) file(s)"
            line += String(format: "; the hands queue paid %.0f us a result on average, %.0f us at most over %ld results", avg, worst, count)
            if s.labelsDropped > 0 { line += "; \(s.labelsDropped) label(s) never reached a file" }
            if !s.trimmed.isEmpty { line += "; deleted \(s.trimmed.count) older file(s) to stay in the folder's cap" }
            if let failure = s.failure { line += "; failed: \(failure)" }
            log(line)
            completion?()
        }
    }

    /// Makes the folder and keeps it out of the phone's backups (a trace holds the wearer's hand geometry and camera path; it is
    /// copied off on purpose, not swept into a backup or iCloud).
    static func prepare(_ directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    /// The session stamp in file names: local time, sortable (yyyyMMdd-HHmmss).
    static func stamp(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: date)
    }

    /// Where traces go: Documents/HandTraces, which Files shows under Afterglow (the app shares its Documents, as for session.log).
    static var defaultDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("HandTraces", isDirectory: true)
    }
}
