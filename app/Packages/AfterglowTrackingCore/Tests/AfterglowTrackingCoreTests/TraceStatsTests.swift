import XCTest
import simd
@testable import AfterglowTrackingCore

final class TraceStatsTests: XCTestCase {
    private func hands(_ frames: [[RawHand]], thermal: (Int) -> String = { _ in "nominal" }) -> HandTrace {
        TraceFixture.trace(frames: frames.count, thermal: thermal) { frames[$0] }
    }
    private let h = Rig.hand()

    func testPercentilesAndQuartilesByHand() {
        XCTAssertEqual(TraceStats.percentile([1, 2, 3, 4], 0.5), 2.5)
        XCTAssertEqual(TraceStats.percentile([1, 2, 3, 4, 5], 0.25), 2)
        XCTAssertEqual(TraceStats.percentile([1, 2, 3, 4, 5], 0.75), 4)
        XCTAssertEqual(TraceStats.percentile([1, 2, 3, 4, 5], 0.95), 4.8, accuracy: 1e-12)
        let q = TraceStats.quartiles([5, 1, 3, 2, 4])
        XCTAssertEqual([q.q1, q.median, q.q3], [2, 3, 4])
        XCTAssertEqual(q.iqr, 2)
        XCTAssertEqual(TraceStats.quartiles([]).count, 0)
    }

    func testRateIntervalsAndDelays() {
        let s = TraceStats.compute(TraceFixture.trace(frames: 21, delay: 0.08) { _ in [Rig.hand()] })
        XCTAssertEqual(s.frames, 21)
        XCTAssertEqual(s.durationSeconds, 1.0, accuracy: 1e-9)
        XCTAssertEqual(s.resultRateHz, 20, accuracy: 1e-9)
        XCTAssertEqual(s.captureIntervalMs.median, 50, accuracy: 1e-6)
        XCTAssertEqual(s.captureIntervalMs.p95, 50, accuracy: 1e-6)
        XCTAssertEqual(s.captureIntervalMs.count, 20)
        XCTAssertEqual(s.arrivalDelayMs.median, 80, accuracy: 1e-6)
        XCTAssertEqual(s.arrivalDelayMs.mean, 80, accuracy: 1e-6)
    }

    func testDropoutRunsAreTheResultsAHandMissedBetweenSightings() {
        // present: P P _ _ P P P _ P P  -> runs of 2 and 1
        let pattern = [true, true, false, false, true, true, true, false, true, true]
        let s = TraceStats.compute(hands(pattern.map { $0 ? [h] : [] }))
        XCTAssertEqual(s.dropoutRuns, [2, 1])
        XCTAssertEqual(s.dropoutMeanRun, 1.5)
        XCTAssertEqual(s.dropoutFractionAtLeast3, 0)
        XCTAssertEqual(s.dropoutHistogram, [1, 1, 0, 0, 0])
        XCTAssertEqual(s.handsLost, 0, "short gaps are dropouts, not losses")
    }

    func testHistogramBuckets() {
        var s = TraceStatistics()
        s.dropoutRuns = [1, 2, 3, 4, 5, 8, 9, 40]
        XCTAssertEqual(s.dropoutHistogram, [1, 1, 2, 2, 2])
        XCTAssertEqual(s.dropoutFractionAtLeast3, 6.0 / 8)
    }

    func testChiralityFlipsPerMinute() {
        let seq: [RawHand.Chirality] = [.right, .right, .left, .left, .right]
        let s = TraceStats.compute(hands(seq.map { [Rig.hand(chirality: $0)] }))
        XCTAssertEqual(s.chiralityFlips, 2)
        XCTAssertEqual(s.durationSeconds, 0.2, accuracy: 1e-9)
        XCTAssertEqual(s.chiralityFlipsPerMinute, 2 / (0.2 / 60), accuracy: 1e-6)
        let withUnknown = TraceStats.compute(hands([.right, .unknown, .left, .left].map { [Rig.hand(chirality: $0)] }))
        XCTAssertEqual(withUnknown.chiralityFlips, 0, "an unknown label is not a flip")
    }

    func testHandsLostNeedsMoreThanTheGraceAndIgnoresTheTrailingEdge() {
        // seen for 4 results, then nothing for 27: gone 0.65 s before the trace ends -> lost
        func lost(visible: Int, total: Int) -> Int { TraceStats.compute(hands((0..<total).map { $0 < visible ? [h] : [] })).handsLost }
        XCTAssertEqual(lost(visible: 4, total: 31), 1)
        XCTAssertEqual(lost(visible: 4, total: 4 + 12), 0, "absent for 0.55 s at the end: not yet lost (the solver would still hold it)")
        XCTAssertEqual(lost(visible: 4, total: 4 + 13), 1, "absent 0.6 s of capture time past the last sighting: lost")
        XCTAssertEqual(lost(visible: 40, total: 40), 0)
        let s = TraceStats.compute(hands((0..<31).map { $0 < 4 ? [h] : [] }))
        XCTAssertEqual(s.handsLostPerMinute, 1 / (1.5 / 60), accuracy: 1e-6)
    }

    func testAGapOverTheGraceIsALossAndNotADropoutAndTheHandComingBackIsANewTrack() {
        let pattern = (0..<40).map { ($0 < 4 || $0 >= 20) ? [h] : [] }   // absent for 16 results = 0.8 s
        let s = TraceStats.compute(hands(pattern))
        XCTAssertEqual(s.handsLost, 1)
        XCTAssertTrue(s.dropoutRuns.isEmpty)
        let shorter = TraceStats.compute(hands((0..<40).map { ($0 < 4 || $0 >= 14) ? [h] : [] }))   // 10 results = 0.5 s
        XCTAssertEqual(shorter.handsLost, 0)
        XCTAssertEqual(shorter.dropoutRuns, [10])
    }

    func testTwoHandsAreFollowedSeparately() {
        let a = Rig.hand(at: SIMD2(500, 700), chirality: .left), b = Rig.hand(at: SIMD2(1400, 700), chirality: .right)
        // b misses two results; a never does. Order within a result changes: association must not care.
        let pattern: [[RawHand]] = (0..<12).map { i in (i == 5 || i == 6) ? [a] : (i % 2 == 0 ? [a, b] : [b, a]) }
        let s = TraceStats.compute(hands(pattern))
        XCTAssertEqual(s.dropoutRuns, [2])
        XCTAssertEqual(s.chiralityFlips, 0)
        XCTAssertEqual(s.handsLost, 0)
    }

    func testImpossiblePoseProxyCountsPalmSpanJumps() {
        let sizes: [Float] = [2, 2, 3.5, 3.5, 3.4, 2, 2]   // 2 -> 3.5 (+75%), 3.4 -> 2 (-41%)
        let s = TraceStats.compute(hands(sizes.map { [Rig.hand(scale: $0)] }))
        XCTAssertEqual(s.impossiblePoses, 2)
        let smooth = TraceStats.compute(hands([2, 2.2, 2.4, 2.6].map { [Rig.hand(scale: $0)] }))
        XCTAssertEqual(smooth.impossiblePoses, 0)
    }

    func testThermalSecondsAttributeEachIntervalToTheStateBeforeIt() {
        let s = TraceStats.compute(hands((0..<11).map { _ in [h] }, thermal: { $0 < 5 ? "nominal" : "fair" }))
        XCTAssertEqual(s.thermalSeconds["nominal"] ?? 0, 0.25, accuracy: 1e-9)
        XCTAssertEqual(s.thermalSeconds["fair"] ?? 0, 0.25, accuracy: 1e-9)
    }

    func testTipDistanceAtLabelledOnsetAndRelease() {
        // Tips 150 px apart until result 4, 20 px apart from result 5.
        var trace = hands((0..<10).map { [Rig.hand(tipGapPx: $0 < 5 ? 150 : 20)] })
        let span = HandGeometry.palmSpan(TraceFixture.quantized(Rig.hand(tipGapPx: 20)).landmarks)
        let t = { (i: Int) in trace.frames[i].captureMicros }
        trace.entries.append(.label(TraceLabel(micros: t(6) + 10_000, event: .pinchStart, side: .right)))
        trace.entries.append(.label(TraceLabel(micros: t(2), event: .pinchEnd, side: .right)))
        let s = TraceStats.compute(trace)
        XCTAssertEqual(s.labelCount, 2)
        XCTAssertEqual(s.tipDistanceAtOnset.count, 1)
        XCTAssertEqual(s.tipDistanceAtOnset.median, Double(20 / span), accuracy: 1e-4)
        XCTAssertEqual(s.tipDistanceAtRelease.median, Double(150 / span), accuracy: 1e-4)
        // A label far from any result has no distance.
        var far = trace
        far.entries.append(.label(TraceLabel(micros: t(9) + 5_000_000, event: .pinchStart, side: .right)))
        XCTAssertEqual(TraceStats.compute(far).tipDistanceAtOnset.count, 1)
    }

    func testOnsetQuartilesAcrossLabels() {
        var trace = hands((0..<9).map { [Rig.hand(tipGapPx: Float(10 * (($0 / 3) + 1)))] })   // gaps 10,10,10,20,20,20,30,30,30
        for i in [1, 4, 7] { trace.entries.append(.label(TraceLabel(micros: trace.frames[i].captureMicros, event: .pinchStart, side: .right))) }
        let span = Double(HandGeometry.palmSpan(TraceFixture.quantized(Rig.hand()).landmarks))
        let q = TraceStats.compute(trace).tipDistanceAtOnset
        XCTAssertEqual(q.median, 20 / span, accuracy: 1e-3)
        XCTAssertEqual(q.q1, 15 / span, accuracy: 1e-3)
        XCTAssertEqual(q.q3, 25 / span, accuracy: 1e-3)
    }

    func testTheChiralityTagPicksTheRightHandOfTwo() {
        let a = Rig.hand(at: SIMD2(500, 700), tipGapPx: 20, chirality: .left), b = Rig.hand(at: SIMD2(1400, 700), tipGapPx: 140, chirality: .right)
        var trace = hands([[a, b], [a, b], [a, b]])
        trace.entries.append(.label(TraceLabel(micros: trace.frames[1].captureMicros, event: .pinchStart, side: .left)))
        let span = Double(HandGeometry.palmSpan(TraceFixture.quantized(a).landmarks))
        XCTAssertEqual(TraceStats.compute(trace).tipDistanceAtOnset.median, 20 / span, accuracy: 1e-3)
        // An unknown side with two hands is ambiguous with no chirality to go on; both hands are candidates and the first is taken.
        trace.entries.removeLast()
        trace.entries.append(.label(TraceLabel(micros: trace.frames[1].captureMicros, event: .pinchStart, side: .right)))
        XCTAssertEqual(TraceStats.compute(trace).tipDistanceAtOnset.median, 140 / span, accuracy: 1e-3)
    }

    // MARK: jitter

    private func sineTrace(hz: Double = 20, frames n: Int = 70, amplitude: Float, frequency: Double, drift: Float = 0) -> HandTrace {
        var trace = HandTrace(header: TraceFixture.header)
        for i in 0..<n {
            let t = Double(i) / hz
            let wobble = amplitude * Float(sin(2 * Double.pi * frequency * t))
            var hand = Rig.hand()
            hand.landmarks = hand.landmarks.map { $0 + SIMD2(wobble + drift * Float(i), wobble) }
            let ctx = Rig.frame(100 + t)
            trace.entries.append(.frame(TraceFrame.capture([TraceFixture.quantized(hand)], frame: ctx, arrivalTime: 100 + t + 0.08)))
        }
        return trace
    }

    func testBandPowersOfAPureSineByHand() {
        // fs 32 Hz, 64 samples: bins are 0.5 Hz apart, 2.5 Hz is bin 5. A sine of amplitude 3 has variance 4.5, all in the 2-4 Hz band.
        let x = (0..<64).map { 100 + 0.5 * Double($0) + 3 * sin(2 * Double.pi * 2.5 * Double($0) / 32) }   // offset and trend must not matter
        let p = TraceStats.bandPowers(x, sampleRate: 32)
        XCTAssertEqual(p[2]!, 4.5, accuracy: 4.5 * 0.02)
        XCTAssertLessThan(p[0]!, 0.05)
        XCTAssertLessThan(p[1]!, 0.05)
        XCTAssertLessThan(p[3]!, 0.05)
        XCTAssertLessThan(p[4]!, 0.05)
    }

    func testBandAboveNyquistIsNil() {
        let x = (0..<64).map { sin(Double($0)) }
        let p = TraceStats.bandPowers(x, sampleRate: 15)   // Nyquist 7.5: the 7-10 Hz band is out of reach
        XCTAssertNil(p[4])
        XCTAssertNotNil(p[3])
    }

    func testJitterOfAStationaryHandWithAKnownSine() {
        // 2.5 Hz is bin 8 of a 64-sample window at 20 Hz. Amplitude 2 on every landmark's x and y: variance 2 in the 2-4 Hz band.
        let s = TraceStats.compute(sineTrace(amplitude: 2, frequency: 2.5))
        XCTAssertEqual(s.jitterSpans, 1)
        XCTAssertEqual(s.jitterSeconds, 3.2, accuracy: 1e-6)
        let bands = s.jitterBands.map { $0.power }
        XCTAssertEqual(bands[2]!, 2.0, accuracy: 0.06)
        for b in [0, 1, 3, 4] { XCTAssertLessThan(bands[b]!, 0.05, "band \(b)") }
    }

    func testAMovingHandContributesNoJitter() {
        let s = TraceStats.compute(sineTrace(amplitude: 2, frequency: 2.5, drift: 3))   // 3 px per result: a swipe
        XCTAssertEqual(s.jitterSpans, 0)
        XCTAssertNil(s.jitterBands[0].power)
    }

    func testTooShortATrackHasNoJitterSpan() {
        XCTAssertEqual(TraceStats.compute(sineTrace(frames: 63, amplitude: 2, frequency: 2.5)).jitterSpans, 0)
        XCTAssertEqual(TraceStats.compute(sineTrace(frames: 128, amplitude: 2, frequency: 2.5)).jitterSpans, 2)
    }

    func testUnevenSamplingSkipsTheWindow() {
        var trace = sineTrace(frames: 70, amplitude: 2, frequency: 2.5)
        // Delay one result by 40 ms: an interval of 90 ms against a median of 50.
        if case .frame(var f) = trace.entries[30] { f.captureMicros += 40_000; f.arrivalMicros += 40_000; trace.entries[30] = .frame(f) }
        XCTAssertEqual(TraceStats.compute(trace).jitterSpans, 0)
    }

    func testJitterBandsAtAnotherRateDropTheUnreachableBand() {
        let s = TraceStats.compute(sineTrace(hz: 15, amplitude: 2, frequency: 2.34375))   // bin 10 of 64 at 15 Hz
        XCTAssertEqual(s.jitterSpans, 1)
        XCTAssertNil(s.jitterBands[4].power)
        XCTAssertEqual(s.jitterBands[2].power!, 2.0, accuracy: 0.1)
    }

    func testStatsPoolOverTraces() {
        let a = TraceFixture.trace(frames: 21) { _ in [Rig.hand()] }, b = TraceFixture.trace(frames: 11) { _ in [Rig.hand()] }
        let s = TraceStats.compute([a, b])
        XCTAssertEqual(s.traces, 2)
        XCTAssertEqual(s.frames, 32)
        XCTAssertEqual(s.durationSeconds, 1.5, accuracy: 1e-9)
        XCTAssertEqual(s.resultRateHz, 30.0 / 1.5, accuracy: 1e-9)
    }

    func testEmptyInputIsAllZero() {
        let s = TraceStats.compute([HandTrace(header: TraceFixture.header)])
        XCTAssertEqual(s.traces, 0)
        XCTAssertEqual(s.resultRateHz, 0)
        XCTAssertTrue(TraceStats.report(s, title: "x").contains("0 trace(s)"))
    }
}
