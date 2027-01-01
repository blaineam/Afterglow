import XCTest
import simd
@testable import AfterglowTrackingCore

/// The fixes after the recorder's review (hand-tracking.md, M1b): what the solver is told is what the file holds, gaps are gaps,
/// numbers read back exactly, and the gate wants enough data.
final class TraceReviewFixTests: XCTestCase {
    private let header = TraceFixture.header

    /// What the app does with a recorder, without the files: the rounded input to a live solver, the depth it is answered logged, then the
    /// frame is built from that and the solver's output read at the arrival.
    private func live(frames n: Int, solver: HandSolver = HandSolver(), depth: DepthGrid?, hands: (Int) -> [RawHand]) -> HandTrace {
        var trace = HandTrace(header: header)
        for i in 0..<n {
            let t = 100 + Double(i) / 20
            let given = TraceInput.quantized(hands(i), frame: Rig.frame(t, depth: depth))
            let arrival = TraceInput.time(t + 0.08)
            solver.ingest(given.seen, frame: given.frame, detectorMs: 1, shownAt: arrival)
            var f = TraceFrame.capture(given.seen, frame: given.frame, arrivalTime: arrival)
            f.fused = solver.handsWithSlots(at: arrival).map { TraceFused(slot: $0.slot, state: $0.state) }
            trace.entries.append(.frame(f))
        }
        return trace
    }

    // MARK: the wrist put back moves the palm centre the solver reads depth at

    /// The wrist is past the fingertips on some results (where Vision puts it wrong): the solver puts it back before reading the palm's depth.
    private func wristFlips(_ i: Int) -> [RawHand] {
        let flipped = i % 7 == 3
        return [Rig.hand(at: SIMD2(960 + 30 * sinf(Float(i) * 0.2), 720), tipGapPx: 200, wristOffsetUnits: flipped ? SIMD2(-120, -130) : SIMD2(0, 130))]
    }

    func testAReplayReadsTheDepthTheSolverReadWhenItPutTheWristBack() {
        let trace = live(frames: 60, depth: PointDepth(), hands: wristFlips)
        // Some frames' stored palm depth is not what the map says at the centre of the stored landmarks: the solver asked somewhere else.
        var moved = 0
        for f in trace.frames {
            let p = TraceDepthQueries.points(landmarks: f.hands[0].landmarks, width: Rig.width, height: Rig.height)
            if f.handDepth[0]?.palmMedian != PointDepth().medianDepth(at: p[0]) { moved += 1 }
        }
        XCTAssertGreaterThan(moved, 5, "the fixture does trigger the wrist correction")
        XCTAssertEqual(ReplayDriver.mismatches(trace, replayed: ReplayDriver.replay(trace)), [])
    }

    func testSamplingAtThePredictedPointsAloneWouldHaveMissedIt() {
        // The old way: depth read at the points the format predicts. The same wrist frames then replay differently from the live run.
        var trace = HandTrace(header: header)
        let solver = HandSolver()
        for i in 0..<60 {
            let t = 100 + Double(i) / 20
            let given = TraceInput.quantized(wristFlips(i), frame: Rig.frame(t, depth: nil))
            let live = FrameContext(timestamp: given.frame.timestamp, width: Rig.width, height: Rig.height, focalLength: Rig.focal, principalPoint: Rig.principal,
                                    cameraToWorld: given.frame.cameraToWorld, depth: PointDepth())
            let arrival = TraceInput.time(t + 0.08)
            solver.ingest(given.seen, frame: live, detectorMs: 1, shownAt: arrival)
            var f = TraceFrame.capture(given.seen, frame: live, arrivalTime: arrival)   // a plain grid: sampled where the format predicts
            f.fused = solver.handsWithSlots(at: arrival).map { TraceFused(slot: $0.slot, state: $0.state) }
            trace.entries.append(.frame(f))
        }
        XCTAssertFalse(ReplayDriver.mismatches(trace, replayed: ReplayDriver.replay(trace)).isEmpty)
    }

    func testTwoHandsWithOneWristFlippedStillReplayExactly() {
        let trace = live(frames: 80, depth: PointDepth()) { i in
            var out = self.wristFlips(i)
            out.append(Rig.hand(at: SIMD2(400, 700), chirality: .left, wristOffsetUnits: i % 5 == 1 ? SIMD2(60, -120) : SIMD2(0, 130)))
            return out
        }
        XCTAssertEqual(ReplayDriver.mismatches(trace, replayed: ReplayDriver.replay(trace)), [])
        XCTAssertTrue(trace.frames.contains { $0.hands.count == 2 })
    }

    // MARK: numbers read back exactly

    func testEveryStoredNumberReadsBackAsTheSameFloatWhateverTheParserDoes() throws {
        var rng = TestRNG(state: 2026)
        for decimals in 0...6 {
            for _ in 0..<4000 {
                let magnitude = [1.0, 10, 100, 1000, 5000][Int(rng.range(0, 4.99))]
                let v = TraceFixed.quantize(rng.range(-1, 1) * Float(magnitude), decimals)
                let text = TraceFixed.text(v, decimals)
                let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data("[\(text)]".utf8)) as? [NSNumber]).first!.doubleValue
                XCTAssertEqual(TraceFixed.snap(parsed, decimals).bitPattern, v.bitPattern, "\(text) at \(decimals) decimals")
                // A parser that is one step off in the last place, either way.
                XCTAssertEqual(TraceFixed.snap(parsed.nextUp, decimals).bitPattern, v.bitPattern, "\(text) up")
                XCTAssertEqual(TraceFixed.snap(parsed.nextDown, decimals).bitPattern, v.bitPattern, "\(text) down")
            }
        }
    }

    // MARK: header checks

    private func headerLine(_ edit: (String) -> String) -> Data {
        Data((edit(TraceEncoder.line(header)) + "\n").utf8)
    }

    func testAHeaderWithAnImpossibleCameraIsRefused() {
        for bad in ["\"fx\":1384", "\"fy\":1384", "\"cx\":960", "\"cy\":720"] {
            let zeroed = bad.replacingOccurrences(of: ":1384", with: ":0").replacingOccurrences(of: ":960", with: ":99999").replacingOccurrences(of: ":720", with: ":-5")
            XCTAssertThrowsError(try TraceReader.read(data: headerLine { $0.replacingOccurrences(of: bad, with: zeroed) }), bad) { error in
                guard case TraceError.malformedHeader = error else { return XCTFail("\(error)") }
            }
        }
    }

    func testAnotherSliceWithTheSameFormatTagIsNotReadAsHands() {
        XCTAssertThrowsError(try TraceReader.read(data: headerLine { $0.replacingOccurrences(of: "\"slice\":\"hands\"", with: "\"slice\":\"pose\"") })) { error in
            guard case TraceError.malformedHeader(let why) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("pose"))
        }
        XCTAssertNoThrow(try TraceReader.read(data: headerLine { $0 }))
    }

    func testTheSolverFreshFlagRoundTripsAndIsOnlyWrittenWhenFalse() throws {
        XCTAssertFalse(TraceEncoder.line(header).contains("fresh"))
        var h = header
        h.solverFresh = false
        XCTAssertTrue(TraceEncoder.line(h).contains("\"fresh\":false"))
        XCTAssertFalse(try TraceReader.read(data: Data((TraceEncoder.line(h) + "\n").utf8)).trace.header.solverFresh)
        XCTAssertTrue(try TraceReader.read(data: Data((TraceEncoder.line(header) + "\n").utf8)).trace.header.solverFresh)
    }

    func testAHeaderFilterDifferentFromThisBuildsIsReportedNotApplied() {
        var h = header
        XCTAssertTrue(ReplayDriver.warnings(h).isEmpty)
        h.minHandConfidence = 0.5
        XCTAssertTrue(ReplayDriver.warnings(h).contains { $0.contains("result filter") })
    }

    // MARK: gaps in the file

    private func steady(frames n: Int, hz: Double = 20) -> HandTrace {
        TraceFixture.trace(frames: n) { _ in [Rig.hand()] }
    }

    func testARecorderGapIsNotADropoutALostHandOrALongInterval() {
        var trace = steady(frames: 200)
        let cut = trace.entries[80..<130]            // 50 results the recorder never wrote: 2.5 s
        trace.entries.removeSubrange(80..<130)
        guard case .frame(let resume) = trace.entries[80] else { return XCTFail() }
        let without = TraceStats.compute(trace)
        XCTAssertEqual(without.handsLost, 1, "without the note, the gap reads as a hand lost and found again")
        trace.entries.insert(.drops(count: cut.count, micros: resume.captureMicros), at: 80)
        trace.droppedFrames = cut.count
        let with = TraceStats.compute(trace)
        XCTAssertEqual(with.handsLost, 0)
        XCTAssertTrue(with.dropoutRuns.isEmpty)
        XCTAssertLessThan(with.captureIntervalMs.p95, 60, "the interval across the gap is left out")
        XCTAssertEqual(with.resultRateHz, 20, accuracy: 0.5, "the dropped results were produced too")
    }

    func testAReplayDoesNotCompareAfterAGapAndSaysWhy() throws {
        var trace = live(frames: 50, depth: nil) { _ in [Rig.hand()] }
        let removed = trace.entries.remove(at: 25)      // a result the live solver saw and the file lacks
        _ = removed
        guard case .frame(let f) = trace.entries[25] else { return XCTFail() }
        trace.entries.insert(.drops(count: 1, micros: f.captureMicros), at: 25)
        let check = ReplayDriver.check(trace, replayed: ReplayDriver.replay(trace))
        XCTAssertEqual(check.compared, 25)
        XCTAssertEqual(check.skipped, 24)
        XCTAssertEqual(check.differing, [], "the frames before the gap still replay exactly")
        XCTAssertTrue(check.skipReason?.contains("dropped 1") == true)
        XCTAssertFalse(check.comparableAtEnd)
    }

    func testADamagedMiddleLineIsAGapToo() throws {
        let trace = live(frames: 40, depth: nil) { _ in [Rig.hand()] }
        var lines = String(decoding: TraceEncoder.encode(trace), as: UTF8.self).split(separator: "\n").map(String.init)
        lines[21] = "{\"type\":\"frame\",\"t\":"          // line 22
        let read = try TraceReader.read(data: Data((lines.joined(separator: "\n") + "\n").utf8))
        XCTAssertEqual(read.trace.damagedLines, [22])
        let check = ReplayDriver.check(read.trace, replayed: ReplayDriver.replay(read.trace))
        XCTAssertGreaterThan(check.skipped, 0)
        XCTAssertTrue(check.skipReason?.contains("line 22") == true)
        XCTAssertEqual(TraceStats.compute(read.trace).damagedLines, 1)
    }

    // MARK: labels without a side

    func testAnUnsidedLabelWithTwoHandsInViewIsNotGuessedAt() {
        let a = Rig.hand(at: SIMD2(500, 700), tipGapPx: 20, chirality: .left), b = Rig.hand(at: SIMD2(1400, 700), tipGapPx: 140, chirality: .right)
        var trace = TraceFixture.trace(frames: 5) { _ in [a, b] }
        trace.entries.append(.label(TraceLabel(micros: trace.frames[2].captureMicros, event: .pinchStart, side: .unknown)))
        var s = TraceStats.compute(trace)
        XCTAssertEqual(s.tipDistanceAtOnset.count, 0)
        XCTAssertEqual(s.labelsUnresolved, 1)
        XCTAssertTrue(TraceStats.report(s, title: "t").contains("did not"))
        // With one hand in view the label can only be that hand's.
        var one = TraceFixture.trace(frames: 5) { _ in [a] }
        one.entries.append(.label(TraceLabel(micros: one.frames[2].captureMicros, event: .pinchStart, side: .unknown)))
        s = TraceStats.compute(one)
        XCTAssertEqual(s.tipDistanceAtOnset.count, 1)
        XCTAssertEqual(s.labelsUnresolved, 0)
    }

    // MARK: jitter in comparable units

    private func jittering(width: Int, confidence: (Int) -> Float = { _ in 0.9 }, glitch: Bool = false) -> HandTrace {
        let scale = Float(width) / 1920
        var h = header
        h.width = width; h.height = width * 3 / 4
        h.focalLength = Rig.focal * scale; h.principalPoint = Rig.principal * scale
        var trace = HandTrace(header: h)
        for i in 0..<70 {
            let t = Double(i) / 20
            let wobble = 2 * Float(sin(2 * Double.pi * 2.5 * t))
            var hand = Rig.hand()
            hand.landmarks = hand.landmarks.map { ($0 + SIMD2(wobble, wobble)) * scale }
            hand.confidences = (0..<21).map(confidence)
            if glitch { hand.landmarks[12] = i % 2 == 0 ? SIMD2(0, Float(h.height)) : hand.landmarks[12]; hand.confidences[12] = i % 2 == 0 ? 0 : 0.9 }
            let ctx = FrameContext(timestamp: 100 + t, width: h.width, height: h.height, focalLength: h.focalLength, principalPoint: h.principalPoint,
                                   cameraToWorld: matrix_identity_float4x4)
            trace.entries.append(.frame(TraceFrame.capture([hand], frame: ctx, arrivalTime: 100 + t + 0.08)))
        }
        return trace
    }

    func testJitterIsTheSameForTheSameMotionAtAnotherImageSize() {
        let a = TraceStats.compute(jittering(width: 1920)), b = TraceStats.compute(jittering(width: 960))
        XCTAssertEqual(a.jitterSpans, 1)
        XCTAssertEqual(b.jitterSpans, 1)
        XCTAssertEqual(a.jitterBands[2].power!, b.jitterBands[2].power!, accuracy: 0.05)
        XCTAssertEqual(b.imageSizes, ["960x720"])
    }

    func testALandmarkTheDetectorGaveNoConfidenceForDoesNotSetTheBand() {
        let clean = TraceStats.compute(jittering(width: 1920))
        let glitchy = TraceStats.compute(jittering(width: 1920, glitch: true))
        XCTAssertEqual(glitchy.jitterBands[2].power!, clean.jitterBands[2].power!, accuracy: 0.05, "the flickering joint is left out of the window")
        XCTAssertEqual(glitchy.jitterBands[0].power!, clean.jitterBands[0].power!, accuracy: 0.05)
        // A window where most landmarks were unseen has nothing to say.
        XCTAssertEqual(TraceStats.compute(jittering(width: 1920, confidence: { $0 < 8 ? 0.9 : 0 })).jitterSpans, 0)
    }

    // MARK: the gate wants enough data

    private func enough() -> TraceStatistics {
        var s = TraceStatistics()
        s.traces = 1; s.frames = 12_000; s.durationSeconds = 600; s.jitterSpans = 40
        s.cameraSources = ["wide"]; s.imageSizes = ["1920x1440"]
        s.resultRateHz = 20
        s.captureIntervalMs = .init(count: 9, mean: 50, median: 50, p95: 60)
        s.arrivalDelayMs = .init(count: 9, mean: 85, median: 80, p95: 110)
        s.jitterBands = zip(TraceStats.jitterBandEdges, [1.0, 0.8, 0.6, 0.5, 0.4]).map { .init(low: $0.0, high: $0.1, power: $1) }
        s.tipDistanceAtOnset = .init(count: 12, median: 0.3, q1: 0.25, q3: 0.35)
        s.tipDistanceAtRelease = .init(count: 12, median: 0.8, q1: 0.7, q3: 0.9)
        return s
    }

    func testAShortUneventfulRealTraceCannotPassTheGate() {
        var real = enough()
        real.durationSeconds = 20; real.jitterSpans = 0; real.tipDistanceAtOnset = .init(); real.tipDistanceAtRelease = .init()
        real.jitterBands = real.jitterBands.map { var b = $0; b.power = nil; return b }
        let r = TraceFidelity.compare(sim: enough(), real: real)
        XCTAssertFalse(r.passes)
        XCTAssertEqual(r.insufficient.count, 3)
        XCTAssertTrue(r.text().contains("insufficient data"))
        XCTAssertTrue(r.text().contains("GATE FAILS: not enough real data"))
    }

    func testEnoughDataPassesAndTheCountsAreShown() {
        let r = TraceFidelity.compare(sim: enough(), real: enough())
        XCTAssertTrue(r.insufficient.isEmpty)
        XCTAssertTrue(r.passes)
        XCTAssertTrue(r.warnings.contains { $0.contains("press lag") }, "the label-method caveat is always stated")
    }

    func testMixedLensesAndSizesWarn() {
        var real = enough()
        real.cameraSources = ["ultrawide", "wide"]; real.imageSizes = ["1920x1440", "1280x960"]
        let r = TraceFidelity.compare(sim: enough(), real: real)
        XCTAssertTrue(r.warnings.contains { $0.contains("mix lenses") })
        XCTAssertTrue(r.warnings.contains { $0.contains("different image sizes") })
        XCTAssertTrue(r.text().contains("warning:"))
    }

    // MARK: names

    func testPartNamesParse() {
        let stem = TraceStore.fileStem(stamp: "20261216-101500", device: "iPhone17,1", source: "wide")
        let parsed = TraceStore.parse(name: TraceStore.fileName(stem: stem, part: 12))
        XCTAssertEqual(parsed?.stem, stem)
        XCTAssertEqual(parsed?.part, 12)
        XCTAssertNil(TraceStore.parse(name: "session.log"))
        XCTAssertNil(TraceStore.parse(name: "handtrace-x.jsonl"))
    }
}

/// The size claims in docs/RECORDING.md, measured on the recorder's own output.
final class TraceSizeTests: XCTestCase {
    func testBytesPerMinuteForOneAndTwoHandsAtTwentyHertz() throws {
        func perMinute(hands: Int) throws -> Int64 {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("size-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let rec = TraceRecorder(directory: dir, stem: "handtrace-size", info: TraceRecorderInfo(device: "T1,1", cameraSource: "wide", detectorHz: 20),
                                    limits: TraceRecorderLimits(maxFileBytes: 64 << 20, maxPendingFrames: 100_000), queue: DispatchQueue(label: "test.trackrec.size"))
            let solver = HandSolver()
            for i in 0..<1200 {          // a minute
                let t = 100 + Double(i) / 20
                var raw = [Rig.hand(at: SIMD2(700 + 60 * sinf(Float(i) * 0.13), 720 + 30 * cosf(Float(i) * 0.07)), tipGapPx: (i / 25) % 2 == 0 ? 200 : 14, chirality: .right)]
                if hands == 2 { raw.append(Rig.hand(at: SIMD2(1250 + 50 * cosf(Float(i) * 0.11), 700), chirality: .left)) }
                let given = TraceInput.quantized(raw, frame: Rig.frame(t, depth: FlatDepth(near: 0.45, median: 0.46)))
                solver.ingest(given.seen, frame: given.frame, detectorMs: 1)
                let arrival = TraceInput.time(t + 0.08)
                rec.record(given.seen, frame: given.frame, arrivalTime: arrival, trackingState: "normal", thermalState: "nominal", fused: solver.handsWithSlots(at: arrival))
            }
            rec.stop()
            return rec.stats.bytesWritten
        }
        let one = try perMinute(hands: 1), two = try perMinute(hands: 2)
        print("recorder size: one hand \(one / 1024) KB a minute, two hands \(two / 1024) KB a minute at 20 Hz")
        XCTAssertGreaterThan(two, one)
        // The figures docs/RECORDING.md gives (measured: 1.05 MB and 1.95 MB a minute at 20 Hz): about 55 and 100 KB a minute for each hertz.
        XCTAssertLessThan(two, 2_300_000)
        XCTAssertLessThan(one, 1_250_000)
    }
}
