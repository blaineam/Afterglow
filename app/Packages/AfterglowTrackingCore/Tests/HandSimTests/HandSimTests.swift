import XCTest
import simd
import AfterglowTrackingCore
@testable import HandSim

final class SeededRNGTests: XCTestCase {
    func testTheSameSeedGivesTheSameNumbersAndTheyAreSpread() {
        var a = SeededRNG(seed: 7), b = SeededRNG(seed: 7), c = SeededRNG(seed: 8)
        let x = (0..<1000).map { _ in a.unit() }, y = (0..<1000).map { _ in b.unit() }, z = (0..<1000).map { _ in c.unit() }
        XCTAssertEqual(x, y)
        XCTAssertNotEqual(x, z)
        XCTAssertEqual(x.reduce(0, +) / 1000, 0.5, accuracy: 0.05)
        XCTAssertTrue(x.allSatisfy { $0 >= 0 && $0 < 1 })
        var g = SeededRNG(seed: 1)
        let n = (0..<4000).map { _ in g.gaussian() }
        XCTAssertEqual(n.reduce(0, +) / 4000, 0, accuracy: 0.06)
        XCTAssertEqual(sqrt(n.map { $0 * $0 }.reduce(0, +) / 4000), 1, accuracy: 0.06)
    }

    func testTheFirstValuesAreFixedAcrossPlatformsAndReleases() {
        var r = SeededRNG(seed: 42)
        XCTAssertEqual(r.next(), 13679457532755275413)   // the reference SplitMix64 stream
        XCTAssertEqual(r.next(), 2949826092126892291)
    }
}

final class HandRigTests: XCTestCase {
    let identity = matrix_identity_float4x4

    func testFingerBonesKeepTheirLengthWhateverThePose() {
        let flat = HandRig.joints(HandPose(position: SIMD3(0, 0, -0.4), curl: 0, indexCurl: 0), isRight: true)
        for pose in [HandPose(position: SIMD3(0.1, 0.05, -0.5), yaw: 0.6, pitch: 0.3, roll: -0.4, curl: 0.9, indexCurl: 0.8, tipGap: 0.01),
                     HandPose(position: SIMD3(-0.1, 0, -0.3), yaw: 1.3, curl: 0.5, indexCurl: 0.2, tipGap: 0.06)] {
            let bent = HandRig.joints(pose, isRight: false)
            for (a, b) in HandGeometry.bones.prefix(20) {
                XCTAssertEqual(simd_distance(bent[a], bent[b]), simd_distance(flat[a], flat[b]), accuracy: 1e-4, "bone \(a)-\(b)")
            }
        }
    }

    func testTheTipGapIsWhatTheTipsMeasure() {
        for gap: Float in [0.004, 0.02, 0.07] {
            let j = HandRig.joints(HandPose(position: SIMD3(0, 0, -0.4), tipGap: gap), isRight: true)
            XCTAssertEqual(HandRig.tipDistance(j), gap, accuracy: 3e-4)
        }
    }

    func testALeftHandIsTheMirrorOfARightHand() {
        let r = HandRig.joints(HandPose(position: SIMD3(0, 0, -0.4)), isRight: true)
        let l = HandRig.joints(HandPose(position: SIMD3(0, 0, -0.4)), isRight: false)
        for i in 0..<21 { XCTAssertEqual(r[i].x, -l[i].x, accuracy: 1e-5); XCTAssertEqual(r[i].y, l[i].y, accuracy: 1e-5) }
    }

    func testTheCameraProjectsAndTheDepthMatches() throws {
        let cam = SimCamera()
        let p = try XCTUnwrap(cam.project(SIMD3(0, 0, -1), cameraToWorld: identity))
        XCTAssertEqual(p.x, 960, accuracy: 1e-3); XCTAssertEqual(p.y, 720, accuracy: 1e-3)
        let q = try XCTUnwrap(cam.project(SIMD3(0.1, 0.05, -0.5), cameraToWorld: identity))
        XCTAssertEqual(q.x, 960 + 1384 * 0.2, accuracy: 1e-2)
        XCTAssertEqual(q.y, 720 - 1384 * 0.1, accuracy: 1e-2, "up in the world is up (smaller y) in the image")
        XCTAssertNil(cam.project(SIMD3(0, 0, 1), cameraToWorld: identity), "behind the camera")
        XCTAssertEqual(cam.depth(SIMD3(0, 0, -0.5), cameraToWorld: identity), 0.5, accuracy: 1e-6)
    }
}

final class DetectorModelTests: XCTestCase {
    let identity = matrix_identity_float4x4
    func hand(id: Int = 0, x: Float = 0, gap: Float = 0.07, isRight: Bool = true, depth: Float = 0.45) -> SimHand {
        SimHand(id: id, isRight: isRight, joints: HandRig.joints(HandPose(position: SIMD3(x, 0, -depth), tipGap: gap), isRight: isRight))
    }

    func testPerfectNoiseReturnsTheProjectedJointsExactly() throws {
        var d = DetectorModel(noise: .perfect, seed: 1)
        let h = hand()
        let raws = d.detect([h], cameraToWorld: identity)
        XCTAssertEqual(raws.count, 1)
        let expected = try XCTUnwrap(SimCamera().project(h.joints[8], cameraToWorld: identity))
        XCTAssertEqual(raws[0].landmarks[8].x, expected.x, accuracy: 1e-3)
        XCTAssertEqual(raws[0].chirality, .right)
    }

    func testAHandOutsideTheImageIsNotFound() {
        var d = DetectorModel(noise: .perfect, seed: 1)
        XCTAssertTrue(d.detect([hand(x: 0.8)], cameraToWorld: identity).isEmpty)
    }

    func testARealPinchHidesOneTipWithLowConfidence() {
        var noise = DetectorNoise.perfect
        noise.hideTipsUnder = 0.012
        var d = DetectorModel(noise: noise, seed: 3)
        var hidden = 0
        for _ in 0..<40 {
            let raw = d.detect([hand(gap: 0.005)], cameraToWorld: identity)[0]
            if raw.confidences[4] < 0.2 || raw.confidences[8] < 0.2 { hidden += 1 }
        }
        XCTAssertEqual(hidden, 40)
        let open = d.detect([hand(gap: 0.07)], cameraToWorld: identity)[0]
        XCTAssertGreaterThan(open.confidences[4], 0.8)
    }

    func testTwoOverlappingHandsComeBackAsTheNearerOne() {
        var noise = DetectorNoise.perfect
        noise.mergePalmSpans = 1.0
        var d = DetectorModel(noise: noise, seed: 1)
        let raws = d.detect([hand(id: 0, x: 0.0, depth: 0.5), hand(id: 1, x: 0.01, isRight: false, depth: 0.4)], cameraToWorld: identity)
        XCTAssertEqual(raws.count, 1)
        XCTAssertEqual(raws[0].chirality, .left, "the nearer hand, id 1, is the left one")
    }

    func testDropoutsComeInRunsAndAreSeedStable() {
        var noise = DetectorNoise()
        noise.dropoutStart = 0.1; noise.dropoutEnd = 0.3; noise.commonSigmaPx = 0
        func pattern(_ seed: UInt64) -> [Bool] {
            var d = DetectorModel(noise: noise, seed: seed)
            return (0..<200).map { _ in !d.detect([hand()], cameraToWorld: identity).isEmpty }
        }
        XCTAssertEqual(pattern(5), pattern(5))
        XCTAssertNotEqual(pattern(5), pattern(6))
        let missed = pattern(5).filter { !$0 }.count
        XCTAssertGreaterThan(missed, 20); XCTAssertLessThan(missed, 140)
    }
}

/// Hand-computed fixtures for the metrics, so the scorer's own arithmetic is checked.
final class HandEvalTests: XCTestCase {
    func truth(_ id: Int, x: Float, pinched: Bool = false, inView: Bool = true, right: Bool = true) -> Frame.Truth {
        Frame.Truth(id: id, isRight: right, joints: [SIMD3<Float>](repeating: SIMD3(x, 0, -0.4), count: 21), inView: inView, pinched: pinched, depth: 0.4)
    }
    func out(_ slot: Int, x: Float, pinched: Bool = false, right: Bool = true) -> (slot: Int, state: TrackedHandState) {
        (slot, TrackedHandState(joints: [SIMD3<Float>](repeating: SIMD3(x, 0, -0.4), count: 21), pinched: pinched, pinchPoint: .zero,
                                handedness: right ? 1 : 0, confidence: 1, distance: 0.4))
    }

    func testPlacementErrorIsTheMeanJointDistanceInMillimetres() {
        let frames = (0..<10).map { Frame(time: Double($0) / 60, truth: [truth(0, x: 0)], output: [out(0, x: 0.01)]) }
        let m = HandEval.evaluate(frames)
        XCTAssertEqual(m["jointErrP50Mm"]!, 10, accuracy: 1e-3)
        XCTAssertEqual(m["trackedFraction"]!, 1)
        XCTAssertEqual(m["handednessCorrect"]!, 1)
    }

    func testAHandNotTrackedCountsAgainstTheFractionAndAnOutputWithNoHandIsAGhost() {
        var frames = (0..<10).map { Frame(time: Double($0) / 60, truth: [truth(0, x: 0)], output: []) }
        for k in 0..<5 { frames[k].output = [out(0, x: 0)] }
        frames.append(Frame(time: 10.0 / 60, truth: [], output: [out(0, x: 0.5)]))
        let m = HandEval.evaluate(frames)
        XCTAssertEqual(m["trackedFraction"]!, 0.5, accuracy: 1e-9)
        XCTAssertEqual(m["ghostSeconds"]!, 1.0 / 60, accuracy: 1e-9)
    }

    func testPinchLatencyIsFramesFromTheTruthEdgeAtSixtyHertz() {
        // Truth pinches from frame 10 to 40; the output follows at frame 16 and lets go at frame 46.
        let frames = (0..<60).map { k in
            Frame(time: Double(k) / 60, truth: [truth(0, x: 0, pinched: (10..<40).contains(k))],
                  output: [out(0, x: 0, pinched: (16..<46).contains(k))])
        }
        let m = HandEval.evaluate(frames)
        XCTAssertEqual(m["onsetLatencyMeanMs"]!, 100, accuracy: 1e-6)
        XCTAssertEqual(m["releaseLatencyMeanMs"]!, 100, accuracy: 1e-6)
        XCTAssertEqual(m["onsetMissed"]!, 0)
        // tp: frames 16..<40 = 24, fn: 10..<16 = 6, fp: 40..<46 = 6.
        XCTAssertEqual(m["pinchRecall"]!, 24.0 / 30, accuracy: 1e-9)
        XCTAssertEqual(m["pinchPrecision"]!, 24.0 / 30, accuracy: 1e-9)
        XCTAssertEqual(m["falsePinchesPerMin"]!, 0, "a pinch within 0.5 s of the truth's is not a false one")
        XCTAssertEqual(m["stuckPinchSeconds"]!, 0)
    }

    func testAPinchWithNoTruthIsFalseAndALatchedOneIsStuck() {
        let frames = (0..<120).map { k in
            Frame(time: Double(k) / 60, truth: [truth(0, x: 0, pinched: k < 20)],
                  output: [out(0, x: 0, pinched: k < 100)])
        }
        let m = HandEval.evaluate(frames)
        // Truth open from frame 20; stuck from 50 (0.5 s later) to 100: 50 frames.
        XCTAssertEqual(m["stuckPinchSeconds"]!, 50.0 / 60, accuracy: 1e-9)
        XCTAssertEqual(m["releaseLatencyMeanMs"]!, 80.0 / 60 * 1000, accuracy: 1e-6)
        let none = (0..<600).map { k in Frame(time: Double(k) / 60, truth: [truth(0, x: 0)], output: [out(0, x: 0, pinched: (100..<110).contains(k))]) }
        XCTAssertEqual(HandEval.evaluate(none)["falsePinchesPerMin"]!, 6, accuracy: 1e-9, "one false pinch in 10 s")
    }

    func testSwappedSlotsCountAndAHandThatLeftDoesNot() {
        var frames: [Frame] = []
        for k in 0..<10 { frames.append(Frame(time: Double(k) / 60, truth: [truth(0, x: -0.1), truth(1, x: 0.1)], output: [out(0, x: -0.1), out(1, x: 0.1)])) }
        // Slot 0 now follows hand 1 and slot 1 follows hand 0.
        for k in 10..<20 { frames.append(Frame(time: Double(k) / 60, truth: [truth(0, x: -0.1), truth(1, x: 0.1)], output: [out(0, x: 0.1), out(1, x: -0.1)])) }
        XCTAssertEqual(HandEval.evaluate(frames)["slotSwaps"]!, 2)
        // Hand 0 leaves and slot 0 takes hand 1: not a swap.
        var left: [Frame] = (0..<10).map { k in Frame(time: Double(k) / 60, truth: [truth(0, x: -0.1), truth(1, x: 0.1)], output: [out(0, x: -0.1), out(1, x: 0.1)]) }
        left += (10..<20).map { k in Frame(time: Double(k) / 60, truth: [truth(1, x: 0.1)], output: [out(0, x: 0.1)]) }
        XCTAssertEqual(HandEval.evaluate(left)["slotSwaps"]!, 0)
    }

    func testAHandOutOfViewIsNotJudged() {
        let frames = (0..<30).map { k in Frame(time: Double(k) / 60, truth: [truth(0, x: 0, pinched: true, inView: false)], output: []) }
        let m = HandEval.evaluate(frames)
        XCTAssertNil(m["trackedFraction"])
        XCTAssertNil(m["falsePinchesPerMin"].flatMap { $0 > 0 ? $0 : nil }, "an unseen hand cannot be falsely pinching")
    }

    func testLagIsTheShiftThatBestAlignsTheOutputWithTheTruth() {
        // The wrist swings back and forth; the output is the truth 5 frames late.
        func x(_ k: Int) -> Float { 0.1 * sinf(Float(k) * 0.12) }
        let frames = (0..<90).map { k in Frame(time: Double(k) / 60, truth: [truth(0, x: x(k))], output: [out(0, x: x(max(0, k - 5)))]) }
        XCTAssertEqual(HandEval.evaluate(frames)["lagMs"]!, 5.0 / 60 * 1000, accuracy: 1e-6)
        // A constant offset is not lag.
        let offset = (0..<90).map { k in Frame(time: Double(k) / 60, truth: [truth(0, x: x(k))], output: [out(0, x: x(k) + 0.05)]) }
        XCTAssertEqual(HandEval.evaluate(offset)["lagMs"]!, 0, accuracy: 1e-6)
    }

    func testTrailIsHowLongAgoTheHandWasWhereItIsDrawnAndShakeIsTheStepsInIt() {
        // A steady 0.6 m/s, 1 cm a frame, drawn 5 frames late: 83 ms behind and perfectly even.
        func x(_ k: Int) -> Float { 0.01 * Float(k) }
        let late = (0..<60).map { k in Frame(time: Double(k) / 60, truth: [truth(0, x: x(k))], output: [out(0, x: x(k - 5))]) }
        XCTAssertEqual(HandEval.evaluate(late)["trailMs"]!, 5.0 / 60 * 1000, accuracy: 0.01)
        XCTAssertEqual(HandEval.evaluate(late)["shakeMm"]!, 0, accuracy: 0.001)
        // The same hand drawn only at every third frame: it stands for two and jumps 3 cm. The step changes by +3 cm, -3 cm and 0 in turn.
        let stepped = (0..<60).map { k in Frame(time: Double(k) / 60, truth: [truth(0, x: x(k))], output: [out(0, x: x(k / 3 * 3))]) }
        XCTAssertEqual(HandEval.evaluate(stepped)["shakeMm"]!, (30.0 * 30 * 2 / 3).squareRoot(), accuracy: 0.3)
        XCTAssertEqual(HandEval.evaluate(stepped)["trailMs"]!, 1.0 / 60 * 1000, accuracy: 0.5, "0, 1 and 2 frames behind in turn")
        // A hand standing still has neither.
        let still = (0..<60).map { k in Frame(time: Double(k) / 60, truth: [truth(0, x: 0)], output: [out(0, x: k % 2 == 0 ? 0 : 0.001)]) }
        XCTAssertNil(HandEval.evaluate(still)["shakeMm"])
        XCTAssertNil(HandEval.evaluate(still)["trailMs"])
    }
}

final class ScorerTests: XCTestCase {
    func testThereAreAtLeastEightDocumentedScenariosWithUniqueNames() {
        XCTAssertGreaterThanOrEqual(Scenarios.all.count, 8)
        XCTAssertEqual(Set(Scenarios.all.map(\.name)).count, Scenarios.all.count)
        XCTAssertTrue(Scenarios.all.allSatisfy { !$0.note.isEmpty && $0.duration > 0 })
    }

    func testPerfectDetectionWithDepthTracksAndPinchesCleanly() {
        let s = Scenarios.all.first { $0.name == "pinch_hold_drag" }!
        var config = RunConfig(seed: 1)
        config.noise = .perfect; config.lidar = true
        let m = HandEval.evaluate(Runner.run(s, config: config))
        XCTAssertEqual(m["trackedFraction"]!, 1, accuracy: 1e-9)
        XCTAssertLessThan(m["jointErrP50Mm"]!, 25, "the geometry alone is within a centimetre or two with depth")
        XCTAssertEqual(m["handednessCorrect"]!, 1)
        // With no noise the only loss is the debounce: three results at 20 Hz after each edge, both ways.
        XCTAssertGreaterThan(m["pinchPrecision"]!, 0.9)
        XCTAssertGreaterThan(m["pinchRecall"]!, 0.85)
        XCTAssertEqual(m["falsePinchesPerMin"]!, 0)
        XCTAssertEqual(m["onsetMissed"]!, 0)
    }

    func testTwoRunsOfTheSameCodeAreByteIdentical() {
        let some = Array(Scenarios.all.prefix(2))
        XCTAssertEqual(HandScorer.json(HandScorer.run(scenarios: some)), HandScorer.json(HandScorer.run(scenarios: some)))
    }

    func testTheJSONRoundTripsAndTheCheckSeesRegressions() throws {
        let rows = HandScorer.run(scenarios: Array(Scenarios.all.prefix(2)))
        let parsed = try XCTUnwrap(HandScorer.parse(HandScorer.json(rows)))
        XCTAssertEqual(parsed.count, rows.count)
        XCTAssertTrue(HandScorer.compare(baseline: parsed, current: rows).regressions.isEmpty)
        // Make one gated metric much worse.
        var worse = rows
        worse[0].metrics["jointErrP50Mm"] = (worse[0].metrics["jointErrP50Mm"] ?? 10) * 2 + 20
        let result = HandScorer.compare(baseline: parsed, current: worse)
        XCTAssertEqual(result.regressions.map(\.metric), ["jointErrP50Mm"])
        // Better is never a regression, and a vanished row is reported.
        var better = rows
        better[0].metrics["jointErrP50Mm"] = 0
        XCTAssertTrue(HandScorer.compare(baseline: parsed, current: better).regressions.isEmpty)
        XCTAssertEqual(HandScorer.compare(baseline: parsed, current: Array(rows.dropFirst())).missing.count, 1)
    }

    /// The committed numbers of today's behaviour. A change to the solver that moves any gated metric
    /// by more than 5% fails here; the fix is to improve it, or to regenerate the baseline in a commit
    /// that says why (`swift run handeval baseline Baselines/hands-baseline.json`).
    func testTheBehaviourMatchesTheCommittedBaseline() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Baselines/hands-baseline.json")
        let text = try String(contentsOf: url, encoding: .utf8)
        let baseline = try XCTUnwrap(HandScorer.parse(text))
        let result = HandScorer.compare(baseline: baseline, current: HandScorer.defaultRows)
        XCTAssertTrue(result.regressions.isEmpty, "\(result.regressions.map { "\($0.row) \($0.metric) \($0.was) -> \($0.now)" })")
        XCTAssertTrue(result.missing.isEmpty, "\(result.missing)")
    }
}

final class TruthMatchingTests: XCTestCase {
    private func truth(_ id: Int, _ x: Float, _ z: Float) -> Frame.Truth {
        var joints = [SIMD3<Float>](repeating: SIMD3(x, 0, z), count: 21)
        joints[0] = SIMD3(x, 0, z)
        return Frame.Truth(id: id, isRight: true, joints: joints, inView: true, pinched: false, depth: -z)
    }
    private func state(_ x: Float, _ z: Float) -> TrackedHandState {
        TrackedHandState(joints: [SIMD3<Float>](repeating: SIMD3(x, 0, z), count: 21), pinched: false, pinchPoint: .zero, handedness: 1, confidence: 1, distance: -z)
    }

    func testTwoHandsACentimetreApartArePairedByTheLeastTotalDistanceNotTheClosestPairFirst() {
        // The truths are 0.05 m apart in depth and the outputs sit 0.04 m nearer than their truths, one of them
        // drifted sideways: the closest single pair is truth 1 with output 0, which would leave truth 0 with output 1.
        let frame = Frame(time: 0, truth: [truth(0, 0.060, -0.450), truth(1, 0.070, -0.400)],
                          output: [(slot: 0, state: state(0.055, -0.411)), (slot: 1, state: state(0.064, -0.365))])
        XCTAssertEqual(HandEval.match(frame), [0: 0, 1: 1])
    }

    func testMorePairsBeatAShorterTotal() {
        let frame = Frame(time: 0, truth: [truth(0, 0, -0.4), truth(1, 0.25, -0.4)], output: [(slot: 0, state: state(0.12, -0.4)), (slot: 1, state: state(0.9, -0.4))])
        XCTAssertEqual(HandEval.match(frame), [0: 0], "one output is out of reach of both truths: it is a ghost, not a pair")
    }
}

final class LagMetricTests: XCTestCase {
    private func frames(delay: Int, outputMotion: Bool = true) -> [Frame] {
        func x(_ k: Int) -> Float { 0.2 * sinf(Float(k) / 60 * 2 * .pi * 1.5) }
        return (0..<240).map { k in
            let joints = [SIMD3<Float>](repeating: SIMD3(x(k), 0, -0.4), count: 21)
            let shown = [SIMD3<Float>](repeating: SIMD3(outputMotion ? x(max(0, k - delay)) : 0, 0, -0.4), count: 21)
            let t = Frame.Truth(id: 0, isRight: true, joints: joints, inView: true, pinched: false, depth: 0.4)
            return Frame(time: Double(k) / 60, truth: [t], output: [(slot: 0, state: TrackedHandState(joints: shown, pinched: false, pinchPoint: .zero, handedness: 1, confidence: 1, distance: 0.4))])
        }
    }
    func testAnOutputThreeFramesBehindReadsFiftyMilliseconds() {
        XCTAssertEqual(HandEval.evaluate(frames(delay: 3))["lagMs"] ?? -1, 50, accuracy: 1)
    }
    func testAnOutputThatDoesNotFollowTheMotionGivesNoLagFigure() {
        XCTAssertNil(HandEval.evaluate(frames(delay: 0, outputMotion: false))["lagMs"], "no shift fits better than another: no lag to report")
    }

    func testAHandWhoseSlotSwappedIsNotGivenALag() {
        func x(_ k: Int) -> Float { 0.2 * sinf(Float(k) / 60 * 2 * .pi * 1.5) }
        func joints(_ x: Float, _ z: Float) -> [SIMD3<Float>] { [SIMD3<Float>](repeating: SIMD3(x, 0, z), count: 21) }
        func state(_ j: [SIMD3<Float>]) -> TrackedHandState { TrackedHandState(joints: j, pinched: false, pinchPoint: .zero, handedness: 1, confidence: 1, distance: 0.4) }
        func run(swapAt: Int) -> Metrics {
            HandEval.evaluate((0..<240).map { k in
                let moving = joints(x(k), -0.4), still = joints(0.5, -0.4)
                let shown = joints(x(max(0, k - 3)), -0.4)
                let swapped = k >= swapAt
                return Frame(time: Double(k) / 60,
                             truth: [Frame.Truth(id: 0, isRight: true, joints: moving, inView: true, pinched: false, depth: 0.4),
                                     Frame.Truth(id: 1, isRight: false, joints: still, inView: true, pinched: false, depth: 0.4)],
                             output: [(slot: swapped ? 1 : 0, state: state(shown)), (slot: swapped ? 0 : 1, state: state(still))])
            })
        }
        XCTAssertNotNil(run(swapAt: 1000)["lagMs"], "no swap: measured")
        XCTAssertNil(run(swapAt: 100)["lagMs"], "a swap teleports the output onto the hand: no lag to read")
    }
}
