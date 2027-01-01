import XCTest
import simd
@testable import AfterglowTrackingCore

/// A depth map whose answers depend only on where it is asked (so a replay has to ask in the same
/// places), already at the stored precision; the tips have no reading on the right of the image,
/// which sends the solver to the joints behind them.
struct PointDepth: DepthGrid {
    var summary: String { "points" }
    func nearestDepth(at uv: SIMD2<Float>) -> Float? { uv.x > 0.46 ? nil : TraceFixed.quantize(0.35 + 0.1 * uv.y, 3) }
    func medianDepth(at uv: SIMD2<Float>) -> Float? { TraceFixed.quantize(0.3 + 0.2 * uv.x, 3) }
}

/// Records where the solver reads the map.
final class SpyDepth: DepthGrid {
    var medians: [SIMD2<Float>] = []
    var nearests: [SIMD2<Float>] = []
    var summary: String { "spy" }
    func nearestDepth(at uv: SIMD2<Float>) -> Float? { nearests.append(uv); return PointDepth().nearestDepth(at: uv) }
    func medianDepth(at uv: SIMD2<Float>) -> Float? { medians.append(uv); return PointDepth().medianDepth(at: uv) }
}

func sameHands(_ a: [(slot: Int, state: TrackedHandState)], _ b: [(slot: Int, state: TrackedHandState)]) -> Bool {
    a.count == b.count && zip(a, b).allSatisfy { x, y in
        x.slot == y.slot && x.state.joints == y.state.joints && x.state.pinched == y.state.pinched && x.state.pinchPoint == y.state.pinchPoint
            && x.state.handedness == y.state.handedness && x.state.confidence == y.state.confidence && x.state.distance == y.state.distance
    }
}

final class TraceReplayTests: XCTestCase {
    /// What the solver does with a trace's frames when driven directly, with the map answering live.
    private func direct(_ trace: HandTrace, depth: DepthGrid?) -> [[(slot: Int, state: TrackedHandState)]] {
        let solver = ReplayDriver.makeSolver(trace.header)
        return trace.frames.map { f in
            solver.ingest(f.hands.map(\.rawHand), frame: Rig.frame(f.captureTime, depth: depth), detectorMs: 0, shownAt: f.arrivalTime)
            return solver.handsWithSlots(at: f.arrivalTime)
        }
    }

    func testTheFixtureExercisesPinchLossAndReturn() {
        let r = ReplayDriver.replay(TraceFixture.busy(depth: PointDepth()))
        XCTAssertTrue(r.contains { $0.hands.contains { $0.state.pinched } }, "a pinch happens")
        XCTAssertTrue(r.contains { $0.hands.isEmpty }, "the hand is lost")
        XCTAssertTrue(r.contains { $0.hands.count == 2 }, "two hands at once")
        XCTAssertTrue(r.contains { $0.hands.contains { $0.state.pinched } && $0.index > 100 }, "a second pinch after the return")
    }

    func testReplayEqualsTheDirectRunBitForBitWithDepth() {
        let trace = TraceFixture.busy(depth: PointDepth())
        XCTAssertNotNil(trace.frames[0].depthSummary)
        let live = direct(trace, depth: PointDepth())
        let replayed = ReplayDriver.replay(trace)
        XCTAssertEqual(replayed.count, live.count)
        for (r, l) in zip(replayed, live) { XCTAssertTrue(sameHands(r.hands, l), "frame \(r.index)") }
    }

    func testReplayEqualsTheDirectRunWithoutDepth() {
        let trace = TraceFixture.busy()
        XCTAssertNil(trace.frames[0].depthSummary)
        let live = direct(trace, depth: nil)
        for (r, l) in zip(ReplayDriver.replay(trace), live) { XCTAssertTrue(sameHands(r.hands, l), "frame \(r.index)") }
    }

    func testTheRecordedDepthSamplesCoverEverythingTheSolverReads() {
        let trace = TraceFixture.busy(depth: PointDepth())
        let spy = SpyDepth()
        let solver = ReplayDriver.makeSolver(trace.header)
        var usedJoints = false
        for f in trace.frames {
            spy.medians = []; spy.nearests = []
            solver.ingest(f.hands.map(\.rawHand), frame: Rig.frame(f.captureTime, depth: spy), detectorMs: 0, shownAt: f.arrivalTime)
            let points = f.hands.map { TraceDepthQueries.points(landmarks: $0.landmarks, width: Rig.width, height: Rig.height) }
            for q in spy.medians { XCTAssertTrue(points.contains { $0[0] == q }, "median read at an unrecorded point, frame \(f.captureMicros)") }
            for q in spy.nearests {
                XCTAssertTrue(points.contains { $0[1] == q || $0[2] == q || $0[3] == q || $0[4] == q }, "nearest read at an unrecorded point")
                if points.contains(where: { $0[3] == q || $0[4] == q }) { usedJoints = true }
            }
        }
        XCTAssertTrue(usedJoints, "the fixture sends the solver to the joints behind the tips, so that part of the contract is exercised")
    }

    func testReplayIsBitIdenticalAcrossRuns() {
        let trace = TraceFixture.busy(depth: PointDepth())
        let a = ReplayDriver.replay(trace), b = ReplayDriver.replay(trace)
        for (x, y) in zip(a, b) { XCTAssertTrue(sameHands(x.hands, y.hands)) }
    }

    func testReplayDoesNotDependOnHowOftenHandsAtIsPolled() {
        for trace in [TraceFixture.busy(depth: PointDepth()), TraceFixture.busy()] {
            let base = ReplayDriver.replay(trace)
            for hz in [30.0, 60, 120, 1000] {
                let polled = ReplayDriver.replay(trace, extraPollHz: hz)
                XCTAssertEqual(polled.count, base.count)
                for (x, y) in zip(base, polled) { XCTAssertTrue(sameHands(x.hands, y.hands), "poll \(hz) Hz, frame \(x.index)") }
            }
        }
    }

    func testAHandPastItsGraceIsGoneWhetherOrNotAnyonePolledInBetween() {
        // The solver itself, without the driver: the same results fed, polled at some rate or not at all, then a pinched hand coming back.
        // Back 5.7 s after the last result it is a new hand (its loss was noted at the end of the 0.6 s grace, which no poll may move
        // later: a poll a second on would have made it a returning hand with its pinch kept).
        func run(pollEvery: Double?, back: Double) -> [(slot: Int, state: TrackedHandState)] {
            let solver = HandSolver()
            var t = R.feed(solver, [R.hand(tipGapPx: 10)], count: 4)
            if let step = pollEvery { var p = t; while p < t + back { _ = solver.hands(at: p); p += step } }
            t += back
            t = R.feed(solver, [R.hand(tipGapPx: 10)], count: 1, from: t)
            return solver.handsWithSlots(at: t)
        }
        for back in [3.0, 5.7] {
            let reference = run(pollEvery: nil, back: back)
            for step in [1 / 60.0, 0.25, 1.0] { XCTAssertTrue(sameHands(run(pollEvery: step, back: back), reference), "back after \(back) s, polled every \(step) s") }
        }
        XCTAssertEqual(run(pollEvery: nil, back: 3).first?.state.pinched, true, "back within 5 s, still pinched")
        XCTAssertEqual(run(pollEvery: nil, back: 5.7).first?.state.pinched, false, "back after 5 s of grace and loss: a new hand")
    }

    func testRecordedFusedOutputReplaysAsItself() {
        var trace = TraceFixture.busy(depth: PointDepth())
        let first = ReplayDriver.replay(trace)
        for r in first { if case .frame(var f) = trace.entries[r.index] { f.fused = r.fused; trace.entries[r.index] = .frame(f) } }
        XCTAssertTrue(ReplayDriver.mismatches(trace, replayed: ReplayDriver.replay(trace)).isEmpty)
        // Through the file too.
        let read = try! TraceReader.read(data: TraceEncoder.encode(trace)).trace
        XCTAssertEqual(read, trace)
        XCTAssertTrue(ReplayDriver.mismatches(read, replayed: ReplayDriver.replay(read)).isEmpty)
        // And a changed result is noticed.
        if case .frame(var f) = trace.entries[30] { f.fused![0].joints[5].x += 0.0001; trace.entries[30] = .frame(f) }
        XCTAssertEqual(ReplayDriver.mismatches(trace, replayed: ReplayDriver.replay(trace)), [30])
    }

    func testFramesAreProcessedInArrivalOrderAndReportedInFileOrder() {
        let trace = TraceFixture.busy()
        let base = ReplayDriver.replay(trace)
        var shuffled = trace
        shuffled.entries.reverse()   // arrival order differs from file order
        let again = ReplayDriver.replay(shuffled)
        let n = base.count
        for r in again { XCTAssertTrue(sameHands(r.hands, base[n - 1 - r.index].hands), "frame \(r.index)") }
    }

    func testTheHeadersSolverSettingIsApplied() {
        func firstPinch(_ results: Int) -> Int? {
            var trace = TraceFixture.trace(frames: 20) { i in [Rig.hand(tipGapPx: i < 5 ? 200 : 55)] }
            trace.header.pinchStartResults = results
            return ReplayDriver.replay(trace).first { $0.hands.first?.state.pinched == true }?.index
        }
        XCTAssertEqual(firstPinch(3), 7)
        XCTAssertEqual(firstPinch(4), 8)
    }

    func testReplayLogsThroughTheInjectedClosureAndReadsNoClock() {
        var lines: [String] = []
        _ = ReplayDriver.replay(TraceFixture.busy(), log: { lines.append($0) })
        XCTAssertFalse(lines.isEmpty, "the solver's own log lines come out")
    }
}

private typealias R = Rig

/// The committed golden: a short synthetic trace made by the sim (landmarks and pose only, nothing
/// recorded from a person), and the solver's output on it. A change to the solver that moves this
/// output is either a regression or a deliberate change to accept by regenerating the pair
/// (`AFTERGLOW_UPDATE_GOLDEN=1 swift test --filter testRegenerateTheGolden`) with the reason in the commit.
final class GoldenReplayTests: XCTestCase {
    static let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Resources")

    func testTheGoldenTraceReplaysToTheCommittedOutput() throws {
        let read = try TraceReader.read(url: Self.dir.appendingPathComponent("golden-hands-v1.jsonl"))
        XCTAssertEqual(read.malformedLines + read.unknownLines, 0)
        let expected = try String(contentsOf: Self.dir.appendingPathComponent("golden-hands-v1.expected.txt"), encoding: .utf8)
        let replayed = ReplayDriver.replay(read.trace)
        XCTAssertEqual(ReplayDriver.digest(replayed), expected)
        XCTAssertTrue(expected.contains(":P:"), "the golden includes a pinch")
        XCTAssertEqual(ReplayDriver.digest(ReplayDriver.replay(read.trace, extraPollHz: 240)), expected, "and does not care how often it is polled")
    }

    func testTheGoldenIsSmallSyntheticAndLandmarksOnly() throws {
        let url = Self.dir.appendingPathComponent("golden-hands-v1.jsonl")
        let data = try Data(contentsOf: url)
        XCTAssertLessThan(data.count, 20_000)
        let trace = try TraceReader.read(data: data).trace
        XCTAssertTrue(trace.header.synthetic)
        XCTAssertEqual(trace.header.device, "HandSim")
        XCTAssertTrue(trace.frames.allSatisfy { $0.truth == nil && $0.fused == nil && $0.depthSummary == nil })
        XCTAssertEqual(TraceEncoder.encode(trace), data, "the file is in the canonical byte form")
    }
}
