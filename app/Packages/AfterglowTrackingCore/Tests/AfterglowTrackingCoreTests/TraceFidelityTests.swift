import XCTest
import simd
@testable import AfterglowTrackingCore

final class TraceFidelityTests: XCTestCase {
    /// A statistics value with every compared field set, and so every row countable.
    private func stats() -> TraceStatistics {
        var s = TraceStatistics()
        s.traces = 1; s.frames = 12_000; s.durationSeconds = 600; s.jitterSpans = 40
        s.cameraSources = ["wide"]; s.imageSizes = ["1920x1440"]
        s.resultRateHz = 20
        s.captureIntervalMs = .init(count: 999, mean: 50, median: 50, p95: 60)
        s.arrivalDelayMs = .init(count: 1000, mean: 85, median: 80, p95: 110)
        s.jitterBands = zip(TraceStats.jitterBandEdges, [1.0, 0.8, 0.6, 0.5, 0.4]).map { .init(low: $0.0, high: $0.1, power: $1) }
        s.dropoutRuns = [1, 1, 2, 3, 5]
        s.chiralityFlipsPerMinute = 6
        s.handsLostPerMinute = 2
        s.impossiblePosesPerMinute = 3
        s.tipDistanceAtOnset = .init(count: 10, median: 0.30, q1: 0.25, q3: 0.35)
        s.tipDistanceAtRelease = .init(count: 10, median: 0.80, q1: 0.7, q3: 0.9)
        return s
    }

    func testIdenticalStatisticsAgreeOnEverything() {
        let r = TraceFidelity.compare(sim: stats(), real: stats())
        XCTAssertEqual(r.counted.count, 8)
        XCTAssertEqual(r.agreeing, 8)
        XCTAssertTrue(r.passes)
        XCTAssertTrue(r.rows.allSatisfy { $0.ratio == nil || abs($0.ratio! - 1) < 1e-12 })
        XCTAssertTrue(r.text().contains("8 of 8 counted statistics agree"))
        XCTAssertTrue(r.text().contains("GATE PASSES"))
    }

    private func row(_ r: FidelityReport, _ name: String) -> FidelityRow { r.rows.first { $0.name == name }! }

    func testJitterToleranceIsOnePointFiveXPerBand() {
        var sim = stats()
        sim.jitterBands[2].power! *= 1.49
        XCTAssertTrue(row(TraceFidelity.compare(sim: sim, real: stats()), "jitter PSD 0.5-10 Hz (px^2)").agrees)
        sim.jitterBands[2].power! = stats().jitterBands[2].power! * 1.51
        let r = TraceFidelity.compare(sim: sim, real: stats())
        XCTAssertFalse(row(r, "jitter PSD 0.5-10 Hz (px^2)").agrees)
        XCTAssertFalse(r.rows.first { $0.name.contains("jitter 2.0-4 Hz") }!.agrees)
        sim.jitterBands[2].power! = stats().jitterBands[2].power! / 1.51
        XCTAssertFalse(row(TraceFidelity.compare(sim: sim, real: stats()), "jitter PSD 0.5-10 Hz (px^2)").agrees, "under by 1.5x is as bad as over")
    }

    func testFlipRateToleranceIsTwoX() {
        var sim = stats()
        sim.chiralityFlipsPerMinute = 11.9
        XCTAssertTrue(row(TraceFidelity.compare(sim: sim, real: stats()), "chirality flips / min").agrees)
        sim.chiralityFlipsPerMinute = 12.1
        XCTAssertFalse(row(TraceFidelity.compare(sim: sim, real: stats()), "chirality flips / min").agrees)
        sim.chiralityFlipsPerMinute = 2.9
        XCTAssertFalse(row(TraceFidelity.compare(sim: sim, real: stats()), "chirality flips / min").agrees)
    }

    func testBothRatesTinyCountAsTheSame() {
        var sim = stats(), real = stats()
        sim.handsLostPerMinute = 0.4; real.handsLostPerMinute = 0
        XCTAssertTrue(row(TraceFidelity.compare(sim: sim, real: real), "hands lost / min").agrees)
        sim.handsLostPerMinute = 1; real.handsLostPerMinute = 0
        XCTAssertFalse(row(TraceFidelity.compare(sim: sim, real: real), "hands lost / min").agrees)
    }

    func testProxiesAreWithinTwentyFivePercent() {
        var sim = stats()
        sim.resultRateHz = 24.9
        sim.arrivalDelayMs.median = 99.9
        let r = TraceFidelity.compare(sim: sim, real: stats())
        XCTAssertTrue(row(r, "result rate (Hz)").agrees)
        XCTAssertTrue(row(r, "arrival delay median (ms)").agrees)
        sim.resultRateHz = 25.1
        sim.arrivalDelayMs.median = 100.5
        sim.resultRateHz = 14.9
        let r2 = TraceFidelity.compare(sim: sim, real: stats())
        XCTAssertFalse(row(r2, "result rate (Hz)").agrees)
        XCTAssertFalse(row(r2, "arrival delay median (ms)").agrees)
        sim.arrivalDelayMs.median = 60.1   // 25% under is as near as 25% over
        XCTAssertTrue(row(TraceFidelity.compare(sim: sim, real: stats()), "arrival delay median (ms)").agrees)
    }

    func testMissingDataCannotAgree() {
        var real = stats()
        real.tipDistanceAtOnset = .init()   // no labels recorded
        let r = TraceFidelity.compare(sim: stats(), real: real)
        XCTAssertFalse(row(r, "tip distance at onset (median)").agrees)
        XCTAssertNil(row(r, "tip distance at onset (median)").real)
        XCTAssertEqual(r.agreeing, 7)
        XCTAssertFalse(r.passes, "7 of 8 would clear the bar of 6, but no labels is not enough data to judge")
        XCTAssertTrue(r.insufficient.contains { $0.contains("pinch-start labels") })
        XCTAssertTrue(r.text().contains("not enough real data"))
        var noJitter = stats()
        noJitter.jitterBands = noJitter.jitterBands.map { var b = $0; b.power = nil; return b }
        XCTAssertFalse(row(TraceFidelity.compare(sim: stats(), real: noJitter), "jitter PSD 0.5-10 Hz (px^2)").agrees)
    }

    func testTheGateNeedsSixOfEight() {
        var sim = stats()
        sim.chiralityFlipsPerMinute = 60     // 1
        sim.handsLostPerMinute = 20          // 2
        var r = TraceFidelity.compare(sim: sim, real: stats())
        XCTAssertEqual(r.agreeing, 6)
        XCTAssertTrue(r.passes)
        sim.impossiblePosesPerMinute = 30    // 3
        r = TraceFidelity.compare(sim: sim, real: stats())
        XCTAssertEqual(r.agreeing, 5)
        XCTAssertFalse(r.passes)
        XCTAssertTrue(r.text().contains("GATE FAILS"))
        XCTAssertTrue(r.text().contains("DISAGREE"))
    }

    func testDropoutMeanWithinTwoX() {
        var sim = stats()
        sim.dropoutRuns = [1, 1, 1, 1, 1]       // mean 1 against 2.4
        XCTAssertFalse(row(TraceFidelity.compare(sim: sim, real: stats()), "dropout run length (mean)").agrees)
        sim.dropoutRuns = [2, 2, 2, 3, 4]       // mean 2.6
        XCTAssertTrue(row(TraceFidelity.compare(sim: sim, real: stats()), "dropout run length (mean)").agrees)
        var none = stats(); none.dropoutRuns = []
        XCTAssertTrue(row(TraceFidelity.compare(sim: none, real: none), "dropout run length (mean)").agrees)
    }

    func testFidelityFromRealTracesEndToEnd() {
        let a = TraceFixture.trace(frames: 80) { _ in [Rig.hand()] }
        let r = TraceFidelity.compare(sim: TraceStats.compute(a), real: TraceStats.compute(a))
        XCTAssertGreaterThanOrEqual(r.agreeing, 5, "no labels and no jitter spans in 80 frames of a still hand: the rest agree with themselves")
    }
}

final class ReplayScoreTests: XCTestCase {
    /// A replayed output where hand slot 0 (right) is pinched for the listed arrival-time spans.
    private func replayed(for trace: HandTrace, pinchedSpans: [ClosedRange<Double>]) -> [ReplayFrame] {
        trace.frames.enumerated().map { i, f in
            let pinched = pinchedSpans.contains { $0.contains(f.arrivalTime) }
            let state = TrackedHandState(joints: [SIMD3<Float>](repeating: .zero, count: 21), pinched: pinched, pinchPoint: .zero, handedness: 1, confidence: 0.9, distance: 0.4)
            return ReplayFrame(index: i, captureMicros: f.captureMicros, arrivalMicros: f.arrivalMicros, hands: [(0, state)])
        }
    }
    private func trace() -> HandTrace { TraceFixture.trace(frames: 200, t0: 10, delay: 0) { _ in [Rig.hand()] } }   // 10.0 ... 19.95 s

    func testOnsetAndReleaseLatencyAgainstLabels() {
        var t = trace()
        t.entries.append(.label(TraceLabel(micros: 12_000_000, event: .pinchStart, side: .right)))
        t.entries.append(.label(TraceLabel(micros: 13_000_000, event: .pinchEnd, side: .right)))
        // Solver pinched from 12.25 (first pinched output) to 13.1 (last pinched output: release seen at 13.15).
        let s = ReplayScore.score(t, replayed: replayed(for: t, pinchedSpans: [12.25...13.1]))
        XCTAssertEqual(s.onsetLatenciesMs.count, 1)
        XCTAssertEqual(s.onsetLatenciesMs[0], 250, accuracy: 1e-6)
        XCTAssertEqual(s.releaseLatenciesMs[0], 150, accuracy: 1e-6)
        XCTAssertEqual(s.missedOnsets + s.missedReleases + s.falsePinches, 0)
        XCTAssertEqual(s.solverOnsets, 1)
        XCTAssertTrue(s.text().contains("median 250 ms"))
    }

    func testMissedAndFalsePinches() {
        var t = trace()
        t.entries.append(.label(TraceLabel(micros: 12_000_000, event: .pinchStart, side: .right)))
        t.entries.append(.label(TraceLabel(micros: 13_000_000, event: .pinchEnd, side: .right)))
        t.entries.append(.label(TraceLabel(micros: 15_000_000, event: .pinchStart, side: .right)))   // the solver never pinches here
        // Pinches at 12.25-13.1 (matches) and 17.0-17.5 (no label near: false).
        let s = ReplayScore.score(t, replayed: replayed(for: t, pinchedSpans: [12.25...13.1, 17.0...17.5]))
        XCTAssertEqual(s.missedOnsets, 1)
        XCTAssertEqual(s.falsePinches, 1)
        XCTAssertEqual(s.falsePinchesPerMinute, 1 / (s.durationSeconds / 60), accuracy: 1e-9)
        XCTAssertEqual(s.labelStarts, 2)
    }

    func testAnOnsetBeforeTheLabelWindowIsNotMatched() {
        var t = trace()
        t.entries.append(.label(TraceLabel(micros: 12_000_000, event: .pinchStart, side: .right)))
        let s = ReplayScore.score(t, replayed: replayed(for: t, pinchedSpans: [13.5...14]))   // 1.5 s late
        XCTAssertEqual(s.missedOnsets, 1)
        XCTAssertEqual(s.falsePinches, 1)
    }

    func testLabelSideMustMatchTheSolversHand() {
        var t = trace()
        t.entries.append(.label(TraceLabel(micros: 12_000_000, event: .pinchStart, side: .left)))   // the solver's hand is the right one
        let s = ReplayScore.score(t, replayed: replayed(for: t, pinchedSpans: [12.25...13]))
        XCTAssertEqual(s.missedOnsets, 1)
        var any = trace()
        any.entries.append(.label(TraceLabel(micros: 12_000_000, event: .pinchStart, side: .unknown)))
        XCTAssertEqual(ReplayScore.score(any, replayed: replayed(for: any, pinchedSpans: [12.25...13])).missedOnsets, 0)
    }

    func testNoLabelsStillCountsSolverPinches() {
        let t = trace()
        let s = ReplayScore.score(t, replayed: replayed(for: t, pinchedSpans: [12...13, 15...16]))
        XCTAssertEqual(s.solverOnsets, 2)
        XCTAssertEqual(s.solverReleases, 2)
        XCTAssertEqual(s.falsePinches, 0, "without labels there is nothing to call false")
        XCTAssertTrue(s.text().contains("no owner labels"))
    }
}
