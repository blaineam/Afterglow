import XCTest
import simd
@testable import AfterglowTrackingCore

/// The device recorder's core against a temp folder with fake frames: no device, no Vision, no
/// clock (trace times come from the frames).
final class TraceRecorderTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("trackrec-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private let info = TraceRecorderInfo(device: "TestPhone1,1", cameraSource: "wide", detectorHz: 20, appCommit: "abc", appBuild: "9")

    /// A queue that does not fill by itself: a test that expects every result written must not depend on how fast the writer runs.
    private static let roomy = TraceRecorderLimits(maxPendingFrames: 100_000)

    private func recorder(_ limits: TraceRecorderLimits = TraceRecorderTests.roomy, queue: DispatchQueue = DispatchQueue(label: "test.trackrec"),
                          stem: String = "handtrace-20261216-100000-TestPhone1-1-wide", onFailure: (@Sendable (String) -> Void)? = nil) -> TraceRecorder {
        TraceRecorder(directory: dir, stem: stem, info: info, limits: limits, queue: queue, onFailure: onFailure)
    }

    /// Feeds a live solver and the recorder the same results, like the app's `process` does.
    @discardableResult
    private func feed(_ rec: TraceRecorder, solver: HandSolver = HandSolver(), frames n: Int, from i0: Int = 0, depth: DepthGrid? = FlatDepth(near: 0.45, median: 0.46),
                      hands: (Int) -> [RawHand] = { i in [Rig.hand(at: SIMD2(960 + 40 * sinf(Float(i) * 0.1), 720), tipGapPx: (20..<40).contains(i) ? 12 : 200, chirality: .right)] }) -> HandSolver {
        for i in i0..<(i0 + n) {
            let t = 100 + Double(i) / 20
            let given = TraceInput.quantized(hands(i), frame: Rig.frame(t, depth: depth))   // what the app gives the solver while recording
            let (seen, ctx) = (given.seen, given.frame)
            let arrival = TraceInput.time(t + 0.08)
            let shownAt = TraceInput.time(arrival + Double(i % 3) * 0.011)   // the newest frame's display time: at the arrival or a little after
            solver.ingest(seen, frame: ctx, detectorMs: 5, shownAt: shownAt)
            rec.record(seen, frame: ctx, arrivalTime: arrival, trackingState: "normal", thermalState: i < n / 2 ? "nominal" : "fair",
                       fused: solver.handsWithSlots(at: arrival), shownAt: shownAt)
        }
        return solver
    }

    private func read(_ name: String) throws -> TraceReadResult { try TraceReader.read(url: dir.appendingPathComponent(name)) }

    func testRecordedFileReadsBackAndReplaysAsItself() throws {
        let rec = recorder()
        feed(rec, frames: 100)
        rec.stop()
        let stats = rec.stats
        XCTAssertEqual(stats.framesWritten, 100)
        XCTAssertEqual(stats.framesDropped, 0)
        XCTAssertNil(stats.failure)
        XCTAssertEqual(stats.files.count, 1)
        let r = try read(stats.files[0])
        XCTAssertEqual(r.malformedLines + r.unknownLines, 0)
        XCTAssertFalse(r.truncatedTail)
        let trace = r.trace
        XCTAssertEqual(trace.header.device, "TestPhone1,1")
        XCTAssertEqual(trace.header.cameraSource, "wide")
        XCTAssertEqual(trace.header.width, Rig.width)
        XCTAssertEqual(trace.header.focalLength, Rig.focal)
        XCTAssertEqual(trace.header.appCommit, "abc")
        XCTAssertFalse(trace.header.synthetic)
        XCTAssertEqual(trace.frames.count, 100)
        XCTAssertTrue(trace.frames.allSatisfy { $0.fused != nil && $0.depthSummary == "test" && $0.hands.count == 1 })
        XCTAssertEqual(trace.frames[0].thermalState, "nominal")
        XCTAssertEqual(trace.frames[99].thermalState, "fair")
        XCTAssertEqual(trace.frames[0].handDepth[0]?.palmMedian, 0.46)
        XCTAssertNil(trace.frames[0].shownMicros, "drawn for the arrival itself: nothing to store")
        XCTAssertEqual(trace.frames[1].shownMicros.map { $0 - trace.frames[1].arrivalMicros }, 11_000)
        // The recorded fused stream is what the solver made; replaying the recording through a fresh solver gives it back.
        let replayed = ReplayDriver.replay(trace)
        XCTAssertEqual(ReplayDriver.mismatches(trace, replayed: replayed), [])
        XCTAssertTrue(trace.frames.contains { $0.fused?.first?.pinched == true }, "the fixture pinches, so the check means something")
    }

    func testFramesWithNoHandsAreWrittenAndNothingIsRecordedBeforeTheFirstFrame() throws {
        let rec = recorder()
        rec.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path), "no result, no file")
        let rec2 = recorder()
        feed(rec2, frames: 10, hands: { _ in [] })
        rec2.stop()
        let trace = try read(rec2.stats.files[0]).trace
        XCTAssertEqual(trace.frames.count, 10)
        XCTAssertTrue(trace.frames.allSatisfy { $0.hands.isEmpty && $0.fused == [] })
    }

    func testAFullQueueDropsCountsAndWritesTheCountIntoTheTrace() throws {
        let queue = DispatchQueue(label: "test.blocked")
        let gate = DispatchSemaphore(value: 0)
        queue.async { gate.wait() }          // the writer is busy: nothing drains while frames arrive
        let rec = recorder(TraceRecorderLimits(maxPendingFrames: 8), queue: queue)
        feed(rec, frames: 20)                // never blocks, though the writer is stuck
        XCTAssertEqual(rec.stats.framesDropped, 12)
        gate.signal()
        feed(rec, frames: 10, from: 20)      // and recording goes on once it drains... after a moment: wait for the queue
        rec.stop()
        let stats = rec.stats
        XCTAssertEqual(stats.framesWritten + stats.framesDropped, 30)
        XCTAssertEqual(stats.framesWritten, 30 - stats.framesDropped)
        let r = try read(stats.files[0])
        XCTAssertEqual(r.trace.droppedFrames, stats.framesDropped, "the file says how many results it is missing")
        XCTAssertEqual(r.trace.frames.count, stats.framesWritten)
        XCTAssertEqual(r.unknownLines, 0, "the drops line is part of the format, not an unknown line")
        XCTAssertGreaterThanOrEqual(stats.framesDropped, 12)
    }

    func testDropsAtTheEndAreStillWritten() throws {
        let queue = DispatchQueue(label: "test.blocked2")
        let gate = DispatchSemaphore(value: 0)
        queue.async { gate.wait() }
        let rec = recorder(TraceRecorderLimits(maxPendingFrames: 4), queue: queue)
        feed(rec, frames: 4)                   // fills the queue
        feed(rec, frames: 3, from: 4)          // three dropped
        gate.signal()
        rec.stop()
        let r = try read(rec.stats.files[0])
        XCTAssertEqual(rec.stats.framesDropped, 3)
        XCTAssertEqual(r.trace.droppedFrames, 3)
        XCTAssertEqual(r.trace.frames.count, 4)
    }

    func testRotationBySizeStartsReadablePartsThatEachHaveAHeader() throws {
        let rec = recorder(TraceRecorderLimits(maxFileBytes: 30_000, maxTotalBytes: 10 << 20, maxPendingFrames: 100_000))
        feed(rec, frames: 200)
        rec.stop()
        let stats = rec.stats
        XCTAssertGreaterThan(stats.parts, 2)
        XCTAssertEqual(stats.files.count, stats.parts)
        XCTAssertEqual(stats.files, stats.files.sorted(), "part names sort in order")
        var frames = 0
        for name in stats.files {
            let r = try read(name)
            frames += r.trace.frames.count
            XCTAssertEqual(r.trace.header.device, "TestPhone1,1")
            let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(name).path)[.size] as? NSNumber).int64Value
            XCTAssertLessThan(size, 30_000 + 2_000, "a part overshoots its cap by at most one result")
        }
        XCTAssertEqual(frames, 200, "no result is lost across a rotation")
    }

    func testRotationByDuration() throws {
        let rec = recorder(TraceRecorderLimits(maxFileSeconds: 2, maxPendingFrames: 100_000))
        feed(rec, frames: 100)                 // 5 s of capture time at 20 Hz
        rec.stop()
        XCTAssertEqual(rec.stats.parts, 3)
        XCTAssertEqual(rec.stats.framesWritten, 100)
    }

    func testTheFolderStaysWithinItsBudgetByDeletingTheOldest() throws {
        let limits = TraceRecorderLimits(maxFileBytes: 20_000, maxTotalBytes: 100_000, maxPendingFrames: 100_000)
        let rec = recorder(limits)
        feed(rec, frames: 600)
        rec.stop()
        let entries = TraceStore.list(in: dir)
        let total = entries.reduce(Int64(0)) { $0 + $1.bytes }
        XCTAssertLessThanOrEqual(total, limits.maxTotalBytes)
        XCTAssertGreaterThan(rec.stats.parts, entries.count, "older parts went")
        XCTAssertEqual(entries.last?.name, rec.stats.files.last, "the newest part is kept")
        XCTAssertFalse(entries.contains { $0.name == rec.stats.files.first! })
        // What is left still reads.
        for e in entries { XCTAssertNoThrow(try TraceReader.read(url: e.url)) }
    }

    func testAGeometryChangeStartsANewPartWithItsOwnHeader() throws {
        let rec = recorder()
        feed(rec, frames: 10)
        let t = 200.0
        let ctx = FrameContext(timestamp: t, width: 1280, height: 720, focalLength: SIMD2(900, 900), principalPoint: SIMD2(640, 360), cameraToWorld: matrix_identity_float4x4)
        rec.record([], frame: ctx, arrivalTime: t + 0.05, trackingState: "normal", thermalState: "nominal", fused: [])
        rec.stop()
        XCTAssertEqual(rec.stats.parts, 2)
        XCTAssertEqual(try read(rec.stats.files[1]).trace.header.width, 1280)
    }

    func testAnIOFailureNeverCrashesAndIsReportedOnce() throws {
        // The folder is a file, so nothing can be created in it. The writer is held until all 30 results and the label are queued, so the
        // count of lost results does not depend on how fast it runs.
        try Data("x".utf8).write(to: dir)
        let failures = Counter()
        let queue = DispatchQueue(label: "test.trackrec.failing")
        let gate = DispatchSemaphore(value: 0)
        queue.async { gate.wait() }
        let rec = recorder(queue: queue, onFailure: { _ in failures.bump() })
        feed(rec, frames: 30)
        rec.label(TraceLabel(micros: 1, event: .pinchStart, side: .unknown))
        gate.signal()
        rec.stop()
        let stats = rec.stats
        XCTAssertNotNil(stats.failure)
        XCTAssertTrue(rec.isFailed)
        XCTAssertEqual(failures.value, 1)
        XCTAssertEqual(stats.framesWritten, 0)
        XCTAssertEqual(stats.framesLost, 30)
        XCTAssertEqual(stats.labelsDropped, 1, "a label that never reached a file is counted")
        // Offering more after the failure is harmless.
        let later = recorder()
        later.stop()
    }

    func testAfterAFailureResultsCostNothingAndAreNotCounted() throws {
        try Data("x".utf8).write(to: dir)
        let failed = DispatchSemaphore(value: 0)
        let rec = recorder(onFailure: { _ in failed.signal() })
        feed(rec, frames: 1)
        XCTAssertEqual(failed.wait(timeout: .now() + 10), .success)   // the writer failed on the first result
        let lost = rec.stats.framesLost
        // A frame whose depth would be sampled: the failed recorder returns before capturing anything, so no depth question is asked.
        let spy = SpyDepth()
        rec.record([Rig.hand()], frame: Rig.frame(500, depth: spy), arrivalTime: 500.1, trackingState: "normal", thermalState: "nominal", fused: [])
        feed(rec, frames: 10, from: 1)
        rec.stop()
        XCTAssertEqual(rec.stats.framesLost, lost, "results offered after the failure are not queued and not counted")
        XCTAssertEqual(rec.stats.framesDropped, 0)
        XCTAssertTrue(spy.medians.isEmpty && spy.nearests.isEmpty)
    }

    func testASecondSessionInTheSameSecondNeverReplacesTheFirstFile() throws {
        let a = recorder()
        feed(a, frames: 20)
        a.stop()
        let first = a.stats.files[0]
        let bytes = try Data(contentsOf: dir.appendingPathComponent(first))
        let b = recorder()     // the same stem: a quick off and on
        feed(b, frames: 20, from: 100)
        b.stop()
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(first)), bytes, "the first session's file is untouched")
        XCTAssertEqual(b.stats.files, [first.replacingOccurrences(of: "-p01.", with: "-p02.")])
        XCTAssertEqual(try read(b.stats.files[0]).trace.frames.count, 20)
    }

    func testFinishReturnsAtOnceClosesTheFileAndIgnoresLaterCalls() throws {
        let queue = DispatchQueue(label: "test.trackrec.finish")
        let gate = DispatchSemaphore(value: 0)
        queue.async { gate.wait() }          // a writer stuck in a slow disk
        let rec = recorder(queue: queue)
        feed(rec, frames: 10)
        let done = DispatchSemaphore(value: 0)
        rec.finish { done.signal() }          // returns now, though the writer cannot move
        rec.label(TraceLabel(micros: 5, event: .pinchStart, side: .unknown))     // after the stop: ignored
        feed(rec, frames: 5, from: 10)
        XCTAssertEqual(rec.stats.framesWritten, 0, "nothing has been written yet: finish did not wait")
        gate.signal()
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(rec.stats.framesWritten, 10)
        XCTAssertEqual(try read(rec.stats.files[0]).trace.frames.count, 10)
        XCTAssertTrue(try read(rec.stats.files[0]).trace.labels.isEmpty)
        XCTAssertEqual(rec.stats.parts, 1, "no file was opened after the stop")
    }

    func testLabelsPressedBeforeAnyResultAreCountedWhenTheSessionEndsWithoutOne() throws {
        let rec = recorder()
        rec.label(TraceLabel(micros: 99_900_000, event: .pinchStart, side: .unknown))
        rec.stop()
        XCTAssertEqual(rec.stats.labelsDropped, 1)
        XCTAssertEqual(rec.stats.parts, 0)
    }

    func testTrimmedOldFilesAreReportedByTheStats() throws {
        let limits = TraceRecorderLimits(maxFileBytes: 20_000, maxFileSeconds: 900, maxTotalBytes: 50_000, maxPendingFrames: 100_000)
        let removed = Counter()
        let rec = TraceRecorder(directory: dir, stem: "handtrace-20261216-100000-TestPhone1-1-wide", info: info, limits: limits,
                                queue: DispatchQueue(label: "test.trackrec.trim"), onTrim: { _ in removed.bump() })
        feed(rec, frames: 400)
        rec.stop()
        XCTAssertFalse(rec.stats.trimmed.isEmpty)
        XCTAssertGreaterThan(removed.value, 0)
        XCTAssertTrue(rec.stats.trimmed.allSatisfy { !FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) })
    }

    // MARK: parts and the live solver

    func testALaterPartReplaysOnlyAfterTheOnesBeforeIt() throws {
        let rec = recorder(TraceRecorderLimits(maxFileBytes: 40_000, maxPendingFrames: 100_000))
        feed(rec, frames: 240)
        rec.stop()
        let files = rec.stats.files
        XCTAssertGreaterThanOrEqual(files.count, 3)
        let traces = try files.map { try read($0).trace }
        XCTAssertTrue(traces[0].header.solverFresh)
        XCTAssertFalse(traces[1].header.solverFresh)
        // One solver across the parts, in order, reproduces every recorded frame.
        let solver = ReplayDriver.makeSolver(traces[0].header)
        var carry: Bool?
        var compared = 0
        for t in traces {
            let replayed = ReplayDriver.replay(t, solver: solver)
            let check = ReplayDriver.check(t, replayed: replayed, startsComparable: carry)
            XCTAssertEqual(check.differing, [], "part replayed with its predecessors")
            compared += check.compared
            carry = check.comparableAtEnd
        }
        XCTAssertEqual(compared, 240)
        // A later part alone cannot be compared, and says why instead of reporting a difference.
        let alone = ReplayDriver.check(traces[1], replayed: ReplayDriver.replay(traces[1]))
        XCTAssertEqual(alone.compared, 0)
        XCTAssertEqual(alone.skipped, traces[1].frames.count)
        XCTAssertNotNil(alone.skipReason)
    }

    func testRecordingFromAResetSolverReplaysExactlyEvenAfterAWarmUp() throws {
        // The live solver has run for a while (it has learned a palm size, holds filters and slots); a recording starts by resetting it.
        // Warm-up ends just before the recording's first result (t = 100), so slots, filters and the palm size are all live.
        func warmUp(_ solver: HandSolver) {
            for i in 0..<150 {
                let t = 100 - 150.0 / 20 + Double(i) / 20
                solver.ingest([Rig.hand(at: SIMD2(700 + 2 * Float(i), 760), scale: 2.4, tipGapPx: 60)], frame: Rig.frame(t, depth: FlatDepth(near: 0.45, median: 0.5)), detectorMs: 1)
            }
        }
        let warm = HandSolver(), notReset = HandSolver()
        warmUp(warm); warmUp(notReset)
        warm.reset()
        func session(_ solver: HandSolver) throws -> HandTrace {
            let d = FileManager.default.temporaryDirectory.appendingPathComponent("warm-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: d) }
            let rec = TraceRecorder(directory: d, stem: "handtrace-x", info: info, limits: Self.roomy, queue: DispatchQueue(label: "test.trackrec.warm"))
            feed(rec, solver: solver, frames: 80)
            rec.stop()
            return try TraceReader.read(url: d.appendingPathComponent(rec.stats.files[0])).trace
        }
        let afterReset = try session(warm)
        XCTAssertEqual(ReplayDriver.mismatches(afterReset, replayed: ReplayDriver.replay(afterReset)), [])
        // The same without the reset: the live solver carries state the file cannot reproduce, which is why a recording resets it.
        let carried = try session(notReset)
        XCTAssertFalse(ReplayDriver.mismatches(carried, replayed: ReplayDriver.replay(carried)).isEmpty)
    }

    func testResetEqualsANewSolver() {
        let used = HandSolver()
        for i in 0..<100 { used.ingest([Rig.hand(scale: 2.4)], frame: Rig.frame(5 + Double(i) / 20, depth: FlatDepth(near: 0.45, median: 0.55)), detectorMs: 1) }
        used.pinchStartResults = 4
        used.reset()
        let fresh = HandSolver()
        fresh.pinchStartResults = 4
        for i in 0..<60 {
            let hand = [Rig.hand(at: SIMD2(900 + Float(i), 700), tipGapPx: (20..<40).contains(i) ? 12 : 200)]
            let ctx = Rig.frame(200 + Double(i) / 20, depth: FlatDepth(near: 0.45, median: 0.46))
            used.ingest(hand, frame: ctx, detectorMs: 1); fresh.ingest(hand, frame: ctx, detectorMs: 1)
            XCTAssertTrue(sameHands(used.handsWithSlots(at: ctx.timestamp), fresh.handsWithSlots(at: ctx.timestamp)), "frame \(i)")
        }
    }

    func testDroppedResultsAreAGapInThePositionTheyHappenedAndReplayStopsComparingThere() throws {
        let queue = DispatchQueue(label: "test.trackrec.gap")
        let gate = DispatchSemaphore(value: 0)
        let rec = recorder(TraceRecorderLimits(maxPendingFrames: 5), queue: queue)
        feed(rec, frames: 5)                      // written
        queue.sync {}                            // all five are on disk before the writer is held
        queue.async { gate.wait() }
        let solver = HandSolver()
        feed(rec, solver: solver, frames: 12, from: 5)    // 5 wait for the writer, 7 are dropped
        gate.signal()
        feed(rec, frames: 5, from: 20)
        rec.stop()
        let trace = try read(rec.stats.files[0]).trace
        XCTAssertEqual(trace.droppedFrames, rec.stats.framesDropped)
        let position = trace.entries.firstIndex { if case .drops = $0 { return true } else { return false } }
        XCTAssertNotNil(position, "the drops line keeps its place among the frames")
        let before = trace.entries[..<position!].filter { if case .frame = $0 { return true } else { return false } }.count
        XCTAssertGreaterThanOrEqual(before, 5)
        let check = ReplayDriver.check(trace, replayed: ReplayDriver.replay(trace))
        XCTAssertGreaterThan(check.skipped, 0)
        XCTAssertTrue(check.skipReason?.contains("dropped") == true)
    }

    // MARK: resumed files

    func testResumingKeepsTheStateTheFileEndedIn() throws {
        // The first file ends in thermal "serious" and tracking "limited"; frames written after a resume that are "nominal"/"normal" must
        // say so (a key is written only when it differs from the carried state).
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("resume.jsonl")
        let w = try TraceWriter(url: url, header: TraceFixture.header)
        func frame(_ i: Int, thermal: String, tracking: String) -> TraceFrame {
            var f = TraceFrame.capture([TraceFixture.quantized(Rig.hand())], frame: Rig.frame(100 + Double(i) / 20), arrivalTime: 100.08 + Double(i) / 20,
                                       trackingState: tracking, thermalState: thermal)
            f.depthSummary = "256x192, with confidence"; f.handDepth = [nil]
            return f
        }
        try w.append(frame(0, thermal: "serious", tracking: "limited"))
        try w.append(frame(1, thermal: "serious", tracking: "limited"))
        try w.close()
        let again = try TraceWriter(resuming: url)
        try again.append(frame(2, thermal: "nominal", tracking: "normal"))
        try again.append(frame(3, thermal: "nominal", tracking: "normal"))
        try again.close()
        let frames = try TraceReader.read(url: url).trace.frames
        XCTAssertEqual(frames.map(\.thermalState), ["serious", "serious", "nominal", "nominal"])
        XCTAssertEqual(frames.map(\.trackingState), ["limited", "limited", "normal", "normal"])
        XCTAssertEqual(frames[3].depthSummary, "256x192, with confidence")
    }

    func testAFolderThatBecomesUnwritableMidSessionStopsCleanlyAndKeepsWhatWasWritten() throws {
        let failures = Counter()
        let rec = recorder(TraceRecorderLimits(maxFileSeconds: 1, maxPendingFrames: 100_000), onFailure: { _ in failures.bump() })
        feed(rec, frames: 20)                  // part 1 (the first second) and part 2 are made
        rec.stop()
        let before = rec.stats.framesWritten
        XCTAssertGreaterThan(before, 0)
        // A second session in the same folder, which can no longer make files.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        let queue = DispatchQueue(label: "test.trackrec.later")
        let gate = DispatchSemaphore(value: 0)
        queue.async { gate.wait() }            // all 20 are queued before the writer finds it cannot make the file
        let later = recorder(queue: queue, stem: "handtrace-20261216-120000-TestPhone1-1-wide", onFailure: { _ in failures.bump() })
        feed(later, frames: 20, from: 100)
        gate.signal()
        later.stop()
        XCTAssertNotNil(later.stats.failure)
        XCTAssertEqual(failures.value, 1)
        XCTAssertEqual(later.stats.framesWritten, 0)
        XCTAssertEqual(later.stats.framesLost, 20)
        for name in rec.stats.files { XCTAssertNoThrow(try read(name)) }
    }

    func testReplayOnlyReproducesARecordingBecauseTheSolverIsGivenTheRoundedInput() throws {
        // Feeding the solver the detector's raw floats while the file stores rounded ones makes the recorded output drift from a
        // replay by the rounding; `TraceInput.quantized` is what removes that.
        let rec = recorder()
        let solver = HandSolver()
        for i in 0..<60 {
            let t = 100 + Double(i) / 20
            let hand = Rig.hand(at: SIMD2(960.037 + 40.0123 * sinf(Float(i) * 0.1), 720.0449), tipGapPx: 13.0371)
            let ctx = Rig.frame(t + 0.00000049, depth: FlatDepth(near: 0.45049, median: 0.46049))
            solver.ingest([hand], frame: ctx, detectorMs: 5, shownAt: t + 0.08)
            rec.record([hand], frame: ctx, arrivalTime: t + 0.08, trackingState: "normal", thermalState: "nominal", fused: solver.handsWithSlots(at: t + 0.08))
        }
        rec.stop()
        let trace = try read(rec.stats.files[0]).trace
        XCTAssertFalse(ReplayDriver.mismatches(trace, replayed: ReplayDriver.replay(trace)).isEmpty)
    }

    func testLabelsAreWrittenWithTheSharedClockAndAnEarlyOneWaitsForTheFile() throws {
        let rec = recorder()
        rec.label(TraceLabel(micros: TraceFixed.micros(99.9), event: .pinchStart, side: .right))   // before any result
        feed(rec, frames: 40)
        rec.label(TraceLabel(micros: TraceFixed.micros(102.25), event: .pinchEnd, side: .right))
        rec.stop()
        let trace = try read(rec.stats.files[0]).trace
        XCTAssertEqual(trace.labels.map(\.event), [.pinchStart, .pinchEnd])
        XCTAssertEqual(trace.labels.map(\.time), [99.9, 102.25])
        XCTAssertEqual(trace.labels.map(\.side), [.right, .right])
        XCTAssertEqual(rec.stats.labelsWritten, 2)
    }

    func testStopIsIdempotentAndLaterResultsAreIgnored() throws {
        let rec = recorder()
        feed(rec, frames: 5)
        rec.stop()
        rec.stop()
        feed(rec, frames: 5, from: 5)
        XCTAssertEqual(rec.stats.framesWritten, 5)
        XCTAssertEqual(rec.stats.framesDropped, 0)
    }

    func testTheRecorderTakesNoImagesByConstruction() throws {
        // The API's inputs are the package's own landmark, pose and depth-sample types; the trace has no image field. The file of a
        // recording with a depth map holds numbers only.
        let rec = recorder()
        feed(rec, frames: 20)
        rec.stop()
        let text = try String(contentsOf: dir.appendingPathComponent(rec.stats.files[0]), encoding: .utf8)
        for forbidden in ["base64", "pixel", "image\"", "jpeg", "png"] { XCTAssertFalse(text.lowercased().contains(forbidden), forbidden) }
        for line in text.split(separator: "\n") { XCTAssertTrue(line.hasPrefix("{\"type\":\"")) }
    }

    // MARK: cost (behaviour, not wall-clock: a time bound would fail a busy machine and catch nothing a 50 ms budget does not)

    func testAStuckWriterNeverBlocksTheCallerAndEveryResultIsAccountedFor() throws {
        // Two hands with depth, the heaviest frame the recorder sees, offered while the writer's queue cannot move (a stalled disk).
        let frames = 200
        let hands = [Rig.hand(at: SIMD2(700, 720), chirality: .left), Rig.hand(at: SIMD2(1200, 700), chirality: .right)]
        let solver = HandSolver()
        for i in 0..<10 { solver.ingest(hands, frame: Rig.frame(50 + Double(i) / 20, depth: FlatDepth(near: 0.45, median: 0.46)), detectorMs: 5) }
        let fused = solver.handsWithSlots(at: 50.6)
        let queue = DispatchQueue(label: "test.trackrec.stuck")
        let gate = DispatchSemaphore(value: 0)
        queue.async { gate.wait() }
        let rec = recorder(TraceRecorderLimits(maxPendingFrames: 64), queue: queue)
        for i in 0..<frames {
            rec.record(hands, frame: Rig.frame(100 + Double(i) / 20, depth: FlatDepth(near: 0.45, median: 0.46)), arrivalTime: 100.1 + Double(i) / 20,
                       trackingState: "normal", thermalState: "nominal", fused: fused)
        }
        // Returning at all, with the writer unable to run, is the proof the caller was not blocked.
        XCTAssertEqual(rec.stats.framesDropped, frames - 64)
        gate.signal()
        rec.stop()
        XCTAssertEqual(rec.stats.framesWritten + rec.stats.framesDropped + rec.stats.framesLost, frames, "every result is written or counted")
        XCTAssertEqual(rec.stats.framesWritten, 64)
        // The encoder's line for a two-hand result is big enough to be the worst case the size figures assume.
        var built = TraceFrame.capture(hands, frame: Rig.frame(1, depth: FlatDepth(near: 0.45, median: 0.46)), arrivalTime: 1.08)
        built.fused = fused.map { TraceFused(slot: $0.slot, state: $0.state) }
        var carry = TraceEncoder.CarryState()
        XCTAssertGreaterThan(TraceEncoder.line(built, carry: &carry).utf8.count, 1000)
    }

    func testBytesPerMinuteWithFusedOutputStaysUnderACapAFewHoursFit() throws {
        let rec = recorder(TraceRecorderLimits(maxFileBytes: 64 << 20, maxPendingFrames: 100_000))
        feed(rec, frames: 1200)                // a minute at 20 Hz, one hand, with depth and fused output
        rec.stop()
        let perMinute = rec.stats.bytesWritten
        XCTAssertLessThan(perMinute, 2_000_000, "one hand with fused output: \(perMinute) bytes a minute")
        XCTAssertEqual(rec.stats.bytesWritten, TraceStore.totalBytes(in: dir))
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

final class TraceStoreAndLabelerTests: XCTestCase {
    private var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tracestore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func make(_ name: String, bytes: Int) throws { try Data(repeating: 0x41, count: bytes).write(to: dir.appendingPathComponent(name)) }

    func testNamesSortOldestFirstAndAreSafe() {
        let stem = TraceStore.fileStem(stamp: "20261216-101500", device: "iPhone17,1", source: "ultra wide")
        XCTAssertEqual(stem, "handtrace-20261216-101500-iPhone17-1-ultra-wide")
        XCTAssertEqual(TraceStore.fileName(stem: stem, part: 3), "handtrace-20261216-101500-iPhone17-1-ultra-wide-p03.jsonl")
        XCTAssertFalse(TraceStore.fileStem(stamp: "../x", device: "a/b", source: "").contains("/"))
        XCTAssertLessThan(TraceStore.fileName(stem: "handtrace-20261216-101500-a-b", part: 9), TraceStore.fileName(stem: "handtrace-20261216-101500-a-b", part: 10))
    }

    func testListIgnoresOtherFilesAndTrimDeletesTheOldestExceptKept() throws {
        try make("handtrace-20261201-000000-a-b-p01.jsonl", bytes: 400)
        try make("handtrace-20261202-000000-a-b-p01.jsonl", bytes: 400)
        try make("handtrace-20261203-000000-a-b-p01.jsonl", bytes: 400)
        try make("session.log", bytes: 9_999)
        XCTAssertEqual(TraceStore.list(in: dir).map(\.name), ["handtrace-20261201-000000-a-b-p01.jsonl", "handtrace-20261202-000000-a-b-p01.jsonl", "handtrace-20261203-000000-a-b-p01.jsonl"])
        XCTAssertEqual(TraceStore.totalBytes(in: dir), 1200)
        let gone = TraceStore.trim(in: dir, budget: 400, keeping: ["handtrace-20261203-000000-a-b-p01.jsonl"])
        XCTAssertEqual(gone, ["handtrace-20261201-000000-a-b-p01.jsonl"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("session.log").path), "only traces are touched")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("handtrace-20261203-000000-a-b-p01.jsonl").path))
    }

    func testDeleteAllLeavesTheKeptAndForeignFiles() throws {
        try make("handtrace-20261201-000000-a-b-p01.jsonl", bytes: 10)
        try make("handtrace-20261202-000000-a-b-p01.jsonl", bytes: 10)
        try make("notes.txt", bytes: 10)
        XCTAssertEqual(TraceStore.deleteAll(in: dir, keeping: ["handtrace-20261202-000000-a-b-p01.jsonl"]), 1)
        XCTAssertEqual(TraceStore.list(in: dir).count, 1)
        XCTAssertEqual(TraceStore.deleteAll(in: dir), 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("notes.txt").path))
        XCTAssertEqual(TraceStore.list(in: URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)")).count, 0)
    }

    func testPinchLabelerTogglesDebouncesAndClosesOpenPinches() {
        var l = PinchLabeler(side: .right)
        let a = l.press(at: 10)
        XCTAssertEqual(a?.event, .pinchStart)
        XCTAssertEqual(a?.time, 10)
        XCTAssertEqual(a?.side, .right)
        XCTAssertNil(l.press(at: 10.05), "a bounce")
        XCTAssertTrue(l.pinching)
        XCTAssertEqual(l.press(at: 11.2)?.event, .pinchEnd)
        XCTAssertFalse(l.pinching)
        XCTAssertNil(l.finish(at: 12), "nothing open")
        XCTAssertEqual(l.press(at: 13)?.event, .pinchStart)
        let end = l.finish(at: 14)
        XCTAssertEqual(end?.event, .pinchEnd)
        XCTAssertEqual(end?.time, 14)
        XCTAssertFalse(l.pinching)
    }
}
