import XCTest
import simd
import ARKit
import AfterglowTrackingCore
@testable import Afterglow

/// The on-device hand-trace recorder against a temp folder with fake frames: no camera, no Vision, no
/// device. (The package has the same checks in `TraceRecorderTests`, which run under plain `swift test`;
/// these cover the app's wrapper: the label clock, the Settings-facing summary and delete, the names.)
final class HandRecorderTests: XCTestCase {
    private var dir: URL!
    private let width = 1920, height = 1440

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("handrecorder-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        try? FileManager.default.removeItem(at: dir)
    }

    private struct FlatDepth: DepthGrid {
        func nearestDepth(at uv: SIMD2<Float>) -> Float? { 0.45 }
        func medianDepth(at uv: SIMD2<Float>) -> Float? { 0.46 }
        var summary: String { "fake" }
    }

    private func hand(_ i: Int, pinched: Bool) -> RawHand {
        var u = [SIMD2<Float>](repeating: .zero, count: 21)
        u[0] = SIMD2(0, 130)
        let xs: [Float] = [-45, -15, 15, 45]
        for (f, base) in [5, 9, 13, 17].enumerated() {
            u[base] = SIMD2(xs[f], 0); u[base + 1] = SIMD2(xs[f], -35); u[base + 2] = SIMD2(xs[f], -60); u[base + 3] = SIMD2(xs[f], -80)
        }
        u[1] = SIMD2(-60, 100); u[2] = SIMD2(-80, 70); u[3] = SIMD2(-90, 40)
        let centre = SIMD2<Float>(960 + 30 * sinf(Float(i) * 0.1), 720)
        var px = u.map { centre + $0 * 2 }
        px[4] = px[8] + SIMD2(pinched ? -12 : -200, 0)
        return RawHand(landmarks: px, confidences: [Float](repeating: 0.9, count: 21), confidence: 0.9, chirality: .right)
    }

    private func context(_ t: Double) -> FrameContext {
        FrameContext(timestamp: t, width: width, height: height, focalLength: SIMD2(1384, 1384), principalPoint: SIMD2(960, 720),
                     cameraToWorld: matrix_identity_float4x4, depth: FlatDepth())
    }

    private func recorder(limits: TraceRecorderLimits = TraceRecorderLimits(), queue: DispatchQueue = DispatchQueue(label: "test.handrecorder"),
                          clock: @escaping @Sendable () -> Double = { 1000 }, failure: (@Sendable (String) -> Void)? = nil) -> HandRecorder {
        HandRecorder(directory: dir, source: "wide", hertz: 20, pinchStartResults: 3, stamp: "20261216-101500", device: "iPhone99,9",
                     limits: limits, queue: queue, clock: clock, onFailure: failure)
    }

    /// What `HandTracker.process` does with a recorder: rounded input to the solver, then the tap.
    private func feed(_ r: HandRecorder, _ solver: HandSolver = HandSolver(), count: Int, from first: Int = 0) {
        for i in first..<(first + count) {
            let t = 100 + Double(i) / 20
            let given = r.solverInput([hand(i, pinched: (20..<40).contains(i))], frame: context(t))
            let arrival = TraceInput.time(t + 0.08), shownAt = TraceInput.time(t + 0.095)
            solver.ingest(given.seen, frame: given.frame, detectorMs: 1, shownAt: shownAt)
            r.tap(seen: given.seen, frame: given.frame, arrival: arrival, fused: solver.handsWithSlots(at: arrival), trackingState: "normal", shownAt: shownAt)
        }
    }

    private func read(_ name: String) throws -> TraceReadResult { try TraceReader.read(url: dir.appendingPathComponent(name)) }

    func testRecordingIsAReplayableTraceOfLandmarksAndPoses() throws {
        // 80 results in an instant, where the app takes four seconds: room for all of them, or a slow writer drops what is past 64.
        let r = recorder(limits: TraceRecorderLimits(maxPendingFrames: 200))
        feed(r, count: 80)
        r.stop()
        let name = try XCTUnwrap(r.currentFile)
        XCTAssertTrue(name.hasPrefix("handtrace-20261216-101500-iPhone99-9-wide-p01"))
        let result = try read(name)
        XCTAssertEqual(result.malformedLines + result.unknownLines, 0)
        XCTAssertEqual(result.trace.frames.count, 80)
        XCTAssertEqual(result.trace.header.device, "iPhone99,9")
        XCTAssertEqual(result.trace.header.cameraSource, "wide")
        XCTAssertFalse(result.trace.header.synthetic)
        XCTAssertEqual(ReplayDriver.mismatches(result.trace, replayed: ReplayDriver.replay(result.trace)), [], "the file replays as what the solver did")
        XCTAssertTrue(result.trace.frames.contains { $0.fused?.first?.pinched == true })
        // No images: the file is numbers and short tags.
        let text = try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
        XCTAssertFalse(text.lowercased().contains("base64"))
        XCTAssertTrue(text.split(separator: "\n").allSatisfy { $0.hasPrefix("{\"type\":\"") })
    }

    func testThermalStateIsWrittenPerResult() throws {
        let r = recorder()
        feed(r, count: 5)
        r.stop()
        let trace = try read(try XCTUnwrap(r.currentFile)).trace
        XCTAssertEqual(trace.frames[0].thermalState, ThermalLog.name(ProcessInfo.processInfo.thermalState))
        XCTAssertEqual(trace.frames[0].trackingState, "normal")
    }

    func testAFullQueueDropsAndTheTraceSaysHowMany() throws {
        let queue = DispatchQueue(label: "test.handrecorder.blocked")
        let gate = DispatchSemaphore(value: 0)
        queue.async { gate.wait() }
        let r = recorder(limits: TraceRecorderLimits(maxPendingFrames: 5), queue: queue)
        feed(r, count: 12)                       // returns at once though the writer is stuck
        XCTAssertEqual(r.status.dropped, 7)
        gate.signal()
        r.stop()
        let result = try read(try XCTUnwrap(r.currentFile))
        XCTAssertEqual(result.trace.droppedFrames, 7)
        XCTAssertEqual(result.trace.frames.count, 5)
        XCTAssertEqual(r.status.results, 5)
    }

    func testRotationAndTheFolderCap() throws {
        let limits = TraceRecorderLimits(maxFileBytes: 20_000, maxFileSeconds: 900, maxTotalBytes: 80_000)
        let r = recorder(limits: limits)
        feed(r, count: 500)
        r.stop()
        let files = TraceStore.list(in: dir)
        XCTAssertLessThanOrEqual(files.reduce(Int64(0)) { $0 + $1.bytes }, limits.maxTotalBytes)
        XCTAssertGreaterThan(r.status.parts, files.count, "the oldest parts were deleted")
        XCTAssertEqual(files.last?.name, r.currentFile)
        for f in files { XCTAssertNoThrow(try TraceReader.read(url: f.url)) }
    }

    func testAnIOFailureNeverCrashesAndIsReported() throws {
        try Data("not a folder".utf8).write(to: dir)
        let failures = LockedCounter()
        let queue = DispatchQueue(label: "test.handrecorder.failing")
        let gate = DispatchSemaphore(value: 0)
        queue.async { gate.wait() }              // all 20 are queued before the writer finds it cannot make the file
        let r = recorder(queue: queue, failure: { _ in failures.bump() })
        feed(r, count: 20)
        gate.signal()
        r.pinchPressed(at: 1000)
        r.stop()
        XCTAssertNotNil(r.status.failure)
        XCTAssertEqual(failures.value, 1)
        XCTAssertEqual(r.status.results, 0)
        XCTAssertEqual(r.status.lost, 20)
    }

    func testPinchLabelsToggleDebounceAndEndWithTheRecording() throws {
        let now = LockedClock(100.2)
        let r = recorder(clock: { now.value })
        feed(r, count: 10)
        r.pinchPressed(at: 100.30)               // start
        XCTAssertTrue(r.pinching)
        r.pinchPressed(at: 100.35)               // a bounce: ignored
        r.pinchPressed(at: 100.90)               // end
        XCTAssertFalse(r.pinching)
        r.pinchPressed(at: 101.40)               // start, never ended by the owner
        now.value = 102.00
        r.stop()                                 // ends it
        let labels = try read(try XCTUnwrap(r.currentFile)).trace.labels
        XCTAssertEqual(labels.map(\.event), [.pinchStart, .pinchEnd, .pinchStart, .pinchEnd])
        XCTAssertEqual(labels.map(\.time), [100.30, 100.90, 101.40, 102.00])
        r.pinchPressed(at: 103)                  // after stop: nothing
        XCTAssertEqual(r.core.stats.labelsWritten, 4)
    }

    func testTheHandsQueueIsNotBlockedByTheWriter() throws {
        let queue = DispatchQueue(label: "test.handrecorder.slow")
        let gate = DispatchSemaphore(value: 0)
        queue.async { gate.wait() }              // a writer that is stuck, as a stalled disk would be
        let r = recorder(limits: TraceRecorderLimits(maxPendingFrames: 64), queue: queue)
        feed(r, count: 200)                      // returning at all is the proof: the caller never waits for the writer
        XCTAssertEqual(r.status.dropped, 200 - 64)
        gate.signal()
        r.stop()
        XCTAssertEqual(r.status.results + r.status.dropped + r.status.lost, 200, "every result is written or counted")
    }

    func testFinishReturnsAtOnceAndLaterPressesAreIgnored() throws {
        let queue = DispatchQueue(label: "test.handrecorder.finish")
        let gate = DispatchSemaphore(value: 0)
        queue.async { gate.wait() }
        let r = recorder(queue: queue)
        feed(r, count: 10)
        let done = DispatchSemaphore(value: 0)
        r.finish { done.signal() }                // the main thread would not wait on a slow disk here
        r.pinchPressed(at: 200)
        XCTAssertEqual(r.core.stats.framesWritten, 0)
        gate.signal()
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(r.core.stats.framesWritten, 10)
        XCTAssertEqual(r.core.stats.labelsWritten, 0)
        XCTAssertEqual(r.status.labels, 0)
    }

    func testTheRecordingSolverStartsFromNothingAndTheFileReplaysItExactly() throws {
        // A solver that has been running (a learned palm size, filters, slots) is reset when a recording attaches, as `HandTracker.recorder` does.
        let solver = HandSolver()
        for i in 0..<100 { solver.ingest([hand(i, pinched: false)], frame: context(99.0 + Double(i) / 100), detectorMs: 1) }
        solver.reset()
        let r = recorder()
        feed(r, solver, count: 60)
        r.stop()
        let trace = try read(try XCTUnwrap(r.currentFile)).trace
        XCTAssertTrue(trace.header.solverFresh)
        XCTAssertEqual(ReplayDriver.mismatches(trace, replayed: ReplayDriver.replay(trace)), [])
    }

    func testPressesAreCountedForThePillsNoLabelHint() throws {
        let r = recorder()
        XCTAssertEqual(r.status.labels, 0)
        r.pinchPressed(at: 100)
        r.pinchPressed(at: 100.05)               // a bounce: not a press
        r.pinchPressed(at: 101)
        XCTAssertEqual(r.status.labels, 2)
        r.stop()
    }

    func testNamesAndLocation() {
        XCTAssertTrue(HandRecorder.defaultDirectory.path.hasSuffix("Documents/HandTraces"))
        let stamp = HandRecorder.stamp(Date(timeIntervalSince1970: 0))
        XCTAssertNotNil(stamp.range(of: #"^\d{8}-\d{6}$"#, options: .regularExpression))
        XCTAssertFalse(HandRecorder.deviceModel.isEmpty)
        XCTAssertEqual(ThermalLog.name(.serious), "serious")
        XCTAssertEqual(ARController.trackingName(.normal), "normal")
        XCTAssertEqual(ARController.trackingName(.notAvailable), "notAvailable")
        XCTAssertEqual(ARController.trackingName(.limited(.excessiveMotion)), "limited")
    }

    @MainActor
    func testSettingsRowsListShareAndDeleteTraces() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for n in ["handtrace-20261201-000000-a-b-p01.jsonl", "handtrace-20261202-000000-a-b-p01.jsonl"] {
            try Data(repeating: 0x41, count: 2048).write(to: dir.appendingPathComponent(n))
        }
        try Data("keep".utf8).write(to: dir.appendingPathComponent("session.log"))
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let recording = HandRecording(settings: Settings(launchOptions: [:], persist: false), tracker: nil, device: device, directory: dir)
        XCTAssertEqual(recording.traceCount, 2)
        XCTAssertEqual(recording.traceBytes, 4096)
        XCTAssertEqual(recording.files().map(\.lastPathComponent), ["handtrace-20261201-000000-a-b-p01.jsonl", "handtrace-20261202-000000-a-b-p01.jsonl"])
        XCTAssertNil(recording.badgeTexture, "no badge when nothing records")
        XCTAssertEqual(recording.deleteTraces(), 2)
        XCTAssertEqual(recording.traceCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("session.log").path), "only traces are deleted")
    }
}

/// The recording's control flow (the Settings switch, the lens, backgrounding, a failed file) against a stub tracker and a temp folder.
@MainActor
final class HandRecordingFlowTests: XCTestCase {
    private var dir: URL!
    private var device: MTLDevice!
    private var queue: DispatchQueue!
    private var sessions = 0

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("handrecording-\(UUID().uuidString)")
        device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        queue = DispatchQueue(label: "test.handrecording")
        sessions = 0
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    private final class StubTracker: TraceRecordingTarget {
        var recorder: HandRecorder?
        var pinchStartResults = 3
        var attaches = 0
    }

    private func make(options: [String: String] = [:], tracker: StubTracker) -> (HandRecording, Settings) {
        let settings = Settings(launchOptions: options, persist: false)
        settings.trackRecording = false
        let dir = self.dir!, queue = self.queue!
        var sessions = 0
        let recording = HandRecording(settings: settings, tracker: tracker, device: device, directory: dir, makeRecorder: { source, hertz, psr in
            sessions += 1
            return HandRecorder(directory: dir, source: source, hertz: hertz, pinchStartResults: psr, stamp: "20261216-10150\(sessions)", device: "iPhone99,9",
                                queue: queue, clock: { 1000 })
        })
        return (recording, settings)
    }

    private func feed(_ r: HandRecorder, count: Int, from first: Int = 0) {
        let solver = HandSolver()
        for i in first..<(first + count) {
            let t = 100 + Double(i) / 20
            var u = [SIMD2<Float>](repeating: .zero, count: 21)
            u[0] = SIMD2(0, 130)
            for (f, base) in [5, 9, 13, 17].enumerated() {
                let x = Float([-45, -15, 15, 45][f])
                u[base] = SIMD2(x, 0); u[base + 1] = SIMD2(x, -35); u[base + 2] = SIMD2(x, -60); u[base + 3] = SIMD2(x, -80)
            }
            u[1] = SIMD2(-60, 100); u[2] = SIMD2(-80, 70); u[3] = SIMD2(-90, 40)
            var px = u.map { SIMD2<Float>(960, 720) + $0 * 2 }
            px[4] = px[8] + SIMD2(-200, 0)
            let raw = RawHand(landmarks: px, confidences: [Float](repeating: 0.9, count: 21), confidence: 0.9, chirality: .right)
            let context = FrameContext(timestamp: t, width: 1920, height: 1440, focalLength: SIMD2(1384, 1384), principalPoint: SIMD2(960, 720),
                                       cameraToWorld: matrix_identity_float4x4)
            let given = r.solverInput([raw], frame: context)
            let arrival = TraceInput.time(t + 0.08), shownAt = TraceInput.time(t + 0.095)
            solver.ingest(given.seen, frame: given.frame, detectorMs: 1, shownAt: shownAt)
            r.tap(seen: given.seen, frame: given.frame, arrival: arrival, fused: solver.handsWithSlots(at: arrival), trackingState: "normal", shownAt: shownAt)
        }
    }

    private func headers() throws -> [(source: String, frames: Int)] {
        queue.sync {}      // the recorder's queue has closed every file
        return try TraceStore.list(in: dir).map {
            let t = try TraceReader.read(url: $0.url).trace
            return (t.header.cameraSource, t.frames.count)
        }
    }

    func testTheSwitchStartsAndStopsARecordingAndAttachesToTheTracker() throws {
        let tracker = StubTracker()
        let (recording, settings) = make(tracker: tracker)
        recording.tick(now: 1, head: matrix_identity_float4x4)
        XCTAssertNil(recording.recorder)
        XCTAssertNil(tracker.recorder)
        settings.trackRecording = true
        recording.tick(now: 2, head: matrix_identity_float4x4)
        let r = try XCTUnwrap(recording.recorder)
        XCTAssertTrue(tracker.recorder === r)
        XCTAssertNotNil(recording.badgeTexture)
        feed(r, count: 10)
        settings.trackRecording = false
        recording.tick(now: 3, head: matrix_identity_float4x4)
        XCTAssertNil(recording.recorder)
        XCTAssertNil(tracker.recorder)
        XCTAssertNil(recording.badgeTexture)
        let files = try headers()
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files[0].frames, 10)
    }

    func testALensChangeRestartsIntoANewFileWithItsOwnHeader() throws {
        let tracker = StubTracker()
        let (recording, settings) = make(options: ["dof": "6"], tracker: tracker)
        settings.trackRecording = true
        recording.tick(now: 1, head: matrix_identity_float4x4)
        feed(try XCTUnwrap(recording.recorder), count: 5)
        settings.degreesOfFreedom = 3
        recording.tick(now: 2, head: matrix_identity_float4x4)
        let second = try XCTUnwrap(recording.recorder)
        XCTAssertTrue(tracker.recorder === second)
        feed(second, count: 7, from: 100)
        recording.stop()
        let files = try headers()
        XCTAssertEqual(files.map(\.source), ["wide", "ultrawide"], "the 3DoF and 6DoF data are in separate files")
        XCTAssertEqual(files.map(\.frames), [5, 7])
    }

    func testBackgroundingStopsAndComingBackWithTheSwitchStillOnStartsAgain() throws {
        let tracker = StubTracker()
        let (recording, settings) = make(tracker: tracker)
        settings.trackRecording = true
        recording.tick(now: 1, head: matrix_identity_float4x4)
        feed(try XCTUnwrap(recording.recorder), count: 4)
        recording.appBackgrounded()
        XCTAssertNil(recording.recorder)
        XCTAssertNil(tracker.recorder)
        recording.tick(now: 2, head: matrix_identity_float4x4)
        XCTAssertNotNil(recording.recorder, "back in the foreground with the setting on")
        feed(try XCTUnwrap(recording.recorder), count: 3, from: 50)
        recording.stop()
        XCTAssertEqual(try headers().map(\.frames), [4, 3])
    }

    func testAFailedFileIsDetachedFromTheTrackerAndTheRecordingStaysUntilSwitchedOff() throws {
        try Data("not a folder".utf8).write(to: dir)
        let tracker = StubTracker()
        let (recording, settings) = make(tracker: tracker)
        settings.trackRecording = true
        recording.tick(now: 1, head: matrix_identity_float4x4)
        let r = try XCTUnwrap(recording.recorder)
        feed(r, count: 3)
        queue.sync {}                                   // the writer has met the failure
        recording.tick(now: 2, head: matrix_identity_float4x4)
        XCTAssertNotNil(r.status.failure)
        XCTAssertNil(tracker.recorder, "a failed recording no longer takes the hands queue's time")
        XCTAssertTrue(recording.recorder === r, "the pill keeps saying REC stopped")
        settings.trackRecording = false
        recording.tick(now: 3, head: matrix_identity_float4x4)
        XCTAssertNil(recording.recorder)
    }

    func testNoLabelHintAppearsAfterThirtySecondsWithoutAPress() throws {
        XCTAssertEqual(RecordingBadge.noLabelHintSeconds, 30)
        let tracker = StubTracker()
        let (recording, settings) = make(tracker: tracker)
        settings.trackRecording = true
        recording.tick(now: 1, head: matrix_identity_float4x4)
        let r = try XCTUnwrap(recording.recorder)
        XCTAssertEqual(r.status.labels, 0)
        r.pinchPressed(at: 5)
        XCTAssertEqual(r.status.labels, 1)
        recording.stop()
    }

    func testThePillsSizeAndPlaceAreComputedFromItsConstants() {
        // 104 pt type on a 760 px pane 0.32 m wide at 1 m: 2.5 degrees tall, hung 9 degrees below straight ahead (it was 15, in the lens's vignette).
        XCTAssertEqual(RecordingBadge.textDegrees, 2.5, accuracy: 0.05)
        XCTAssertEqual(RecordingBadge.dropDegrees, 9.1, accuracy: 0.2)
        XCTAssertLessThan(RecordingBadge.dropDegrees, 10)
    }

    // MARK: the Settings rows

    private func button(_ window: SettingsWindow, _ id: String) throws -> ScenePanel.Button {
        try XCTUnwrap(window.panel.buttons.first { $0.id == id }, id)
    }

    func testDeleteNeedsASecondPressWithinThreeSeconds() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 100).write(to: dir.appendingPathComponent("handtrace-20261201-000000-a-b-p01.jsonl"))
        let (recording, settings) = make(tracker: StubTracker())
        let window = SettingsWindow(device: device, settings: settings)
        window.recording = recording
        var clock = 100.0
        window.now = { clock }
        window.layout()
        window.press("traces:delete")
        XCTAssertEqual(recording.files().count, 1, "the first press only asks")
        XCTAssertEqual(try button(window, "traces:delete").label, String(localized: "Tap again to delete"))
        clock += 4                                       // closed and reopened later, a stray tap
        window.layout()
        XCTAssertEqual(try button(window, "traces:delete").label, String(localized: "Delete traces"), "the question times out")
        window.press("traces:delete")
        XCTAssertEqual(recording.files().count, 1, "a late press asks again instead of deleting")
        clock += 1
        window.press("traces:delete")
        XCTAssertEqual(recording.files().count, 0, "a second press within the window deletes")
    }

    func testAnotherPressCancelsADeleteThatWasAskedFor() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 100).write(to: dir.appendingPathComponent("handtrace-20261201-000000-a-b-p01.jsonl"))
        let (recording, settings) = make(tracker: StubTracker())
        let window = SettingsWindow(device: device, settings: settings)
        window.recording = recording
        window.press("traces:delete")
        window.press("toggle:hands")
        window.press("traces:delete")
        XCTAssertEqual(recording.files().count, 1)
    }

    func testShareSaysWhereTheSheetIsOrThatThereIsNothing() throws {
        let (recording, settings) = make(tracker: StubTracker())
        let window = SettingsWindow(device: device, settings: settings)
        window.recording = recording
        var clock = 10.0
        window.now = { clock }
        window.onShareTraces = { .nothingToShare }
        window.press("traces:share")
        XCTAssertEqual(try button(window, "traces:share").label, String(localized: "No traces yet"))
        window.onShareTraces = { .presented }
        window.press("traces:share")
        XCTAssertEqual(try button(window, "traces:share").label, String(localized: "Sheet is on the phone screen"))
        clock += 4
        window.layout()
        XCTAssertEqual(try button(window, "traces:share").label, String(localized: "Share traces"))
    }

    /// The row that sends the newest hand recording to the developer: it never sends an older one while another is being made.
    func testTheSendRowSendsOnlyAFinishedTrace() throws {
        let (recording, settings) = make(tracker: StubTracker())
        let window = SettingsWindow(device: device, settings: settings)
        window.recording = recording
        var clock = 10.0
        window.now = { clock }
        var sends = 0
        window.onSendTrace = { sends += 1; return recording.latestSession() == nil ? .nothingToShare : .presented }
        window.press("traces:dev")
        XCTAssertEqual(try button(window, "traces:dev").label, String(localized: "No traces yet"))
        clock += 4
        window.layout()
        XCTAssertEqual(try button(window, "traces:dev").label, String(localized: "Send hand trace to developer"))
        settings.trackRecording = true
        recording.tick(now: 1, head: matrix_identity_float4x4)
        feed(try XCTUnwrap(recording.recorder), count: 10)
        window.press("traces:dev")
        XCTAssertEqual(try button(window, "traces:dev").label, String(localized: "Stop the recording first"))
        XCTAssertEqual(sends, 1, "nothing is sent while one is being made")
        settings.trackRecording = false
        recording.tick(now: 2, head: matrix_identity_float4x4)
        queue.sync {}
        XCTAssertEqual(recording.latestSession()?.parts.count, 1)
        window.press("traces:dev")
        XCTAssertEqual(try button(window, "traces:dev").label, String(localized: "Sheet is on the phone screen"))
    }

    func testTheSendRowAndTheOwnTrackerRowBothFitThePage() throws {
        let settings = Settings(launchOptions: ["ownTracker": "1"], persist: false)
        let window = SettingsWindow(device: device, settings: settings)
        window.layout()
        let rows = window.panel.buttons
        XCTAssertNotNil(rows.first { $0.id == "traces:dev" })
        XCTAssertNotNil(rows.first { $0.id == "nav:tracker" })
        XCTAssertTrue(rows.allSatisfy { $0.rect.maxY <= 1 }, "every row is on the panel")
        for (i, a) in rows.enumerated() { for b in rows[(i + 1)...] { XCTAssertTrue(a.rect.intersection(b.rect).isEmpty, "\(a.id) and \(b.id) overlap") } }
    }

    /// The own tracker opens the ultra-wide whatever the DoF setting says; a file that said "wide" would be scored against the wrong lens.
    func testTheFileNamesTheLensThatIsOpen() throws {
        XCTAssertEqual(HandRecording.lens(camera: "ultra-wide", degreesOfFreedom: 6), "ultrawide")
        XCTAssertEqual(HandRecording.lens(camera: "wide", degreesOfFreedom: 3), "wide")
        XCTAssertEqual(HandRecording.lens(camera: "none", degreesOfFreedom: 3), "ultrawide", "no camera yet: the setting answers")
        XCTAssertEqual(HandRecording.lens(camera: nil, degreesOfFreedom: 6), "wide")
        let (recording, settings) = make(options: ["dof": "6"], tracker: StubTracker())
        settings.trackRecording = true
        recording.tick(now: 1, head: matrix_identity_float4x4, camera: "ultra-wide")
        feed(try XCTUnwrap(recording.recorder), count: 3)
        recording.stop()
        XCTAssertEqual(try headers().map(\.source), ["ultrawide"])
    }

    func testTheRecordSwitchToggles() throws {
        let settings = Settings(launchOptions: [:], persist: false)
        let window = SettingsWindow(device: device, settings: settings)
        XCTAssertFalse(settings.trackRecording)
        window.press("toggle:trackrec")
        XCTAssertTrue(settings.trackRecording)
        window.press("toggle:trackrec")
        XCTAssertFalse(settings.trackRecording)
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

private final class LockedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t: Double
    init(_ t: Double) { self.t = t }
    var value: Double {
        get { lock.lock(); defer { lock.unlock() }; return t }
        set { lock.lock(); t = newValue; lock.unlock() }
    }
}
