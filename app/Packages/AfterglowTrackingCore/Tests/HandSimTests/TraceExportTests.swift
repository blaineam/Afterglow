import XCTest
import simd
import AfterglowTrackingCore
@testable import HandSim

final class TraceExportTests: XCTestCase {
    private func scenario(_ name: String) -> Scenario { Scenarios.all.first { $0.name == name }! }
    private func config(_ seed: UInt64 = 3, lidar: Bool = true) -> RunConfig { var c = TraceExport.defaultConfig(seed: seed); c.lidar = lidar; return c }

    func testExportIsDeterministicAndSeedDependent() {
        let a = TraceEncoder.encode(TraceExport.trace(scenario("pinch_hold_drag"), config: config(3)))
        let b = TraceEncoder.encode(TraceExport.trace(scenario("pinch_hold_drag"), config: config(3)))
        let c = TraceEncoder.encode(TraceExport.trace(scenario("pinch_hold_drag"), config: config(4)))
        XCTAssertEqual(a, b, "byte-identical for one seed")
        XCTAssertNotEqual(a, c)
    }

    func testExportThenReadThenReplayGivesTheSameFusedOutputAsTheRun() throws {
        // Hands in and out of view, a hand hidden behind the other, crossing hands, a pinch carried off screen.
        for name in ["pinch_hold_drag", "two_hand_cross", "hide_and_return", "edge_exit_return", "pinch_hidden_behind_hand", "head_motion"] {
            let exported = TraceExport.trace(scenario(name), config: config())
            let read = try TraceReader.read(data: TraceEncoder.encode(exported))
            XCTAssertEqual(read.malformedLines + read.unknownLines, 0, name)
            XCTAssertEqual(read.trace, exported, "\(name): the file reads back as exactly what was exported")
            let replayed = ReplayDriver.replay(read.trace)
            XCTAssertEqual(replayed.count, read.trace.frames.count)
            XCTAssertTrue(ReplayDriver.mismatches(read.trace, replayed: replayed).isEmpty, "\(name): replay reproduces the recorded fused output")
            XCTAssertTrue(read.trace.frames.allSatisfy { $0.fused != nil && $0.truth != nil }, name)
            XCTAssertTrue(replayed.contains { !$0.hands.isEmpty }, "\(name): not an empty comparison")
            // And polling the solver between results changes nothing, on a real scenario.
            let polled = ReplayDriver.replay(read.trace, extraPollHz: 120)
            XCTAssertTrue(zip(replayed, polled).allSatisfy { sameFused($0.fused, $1.fused) }, name)
        }
    }

    private func sameFused(_ a: [TraceFused], _ b: [TraceFused]) -> Bool { a == b }

    func testReplayWithoutTheDepthMapDiffersWhereDepthMatters() {
        // Sanity that the depth samples are really used by the replay: dropping them changes the solver's output.
        var trace = TraceExport.trace(scenario("pinch_with_depth_offset"), config: config())
        let withDepth = ReplayDriver.replay(trace)
        for i in trace.entries.indices { if case .frame(var f) = trace.entries[i] { f.depthSummary = nil; f.handDepth = []; trace.entries[i] = .frame(f) } }
        let without = ReplayDriver.replay(trace)
        XCTAssertTrue(zip(withDepth, without).contains { $0.fused != $1.fused })
    }

    func testTheTracedRunAgreesWithTheDirectRunToWithinStoragePrecision() {
        // The trace stores landmarks to 0.1 px and depth to 1 mm, so the traced run is the direct run with that rounding applied to its input.
        for name in ["pinch_hold_drag", "wave_no_pinch", "two_hand_cross"] {
            let s = scenario(name)
            let direct = Runner.run(s, config: config())
            let traced = Runner.runTraced(s, config: config()).frames
            XCTAssertEqual(direct.count, traced.count)
            var worst: Float = 0, pinchDiffs = 0
            for (d, t) in zip(direct, traced) {
                XCTAssertEqual(d.output.count, t.output.count, "\(name) at \(d.time)")
                for (x, y) in zip(d.output, t.output) {
                    worst = max(worst, simd_distance(x.state.joints[0], y.state.joints[0]))
                    if x.state.pinched != y.state.pinched { pinchDiffs += 1 }
                }
            }
            XCTAssertLessThan(worst, 0.005, "\(name): wrist within 5 mm")
            XCTAssertLessThanOrEqual(pinchDiffs, 2, "\(name): pinch flags differ on at most 2 render ticks")
        }
    }

    func testLabelsComeFromTheGroundTruthPinches() {
        let trace = TraceExport.trace(scenario("pinch_hold_drag"), config: config())
        let labels = trace.labels
        XCTAssertEqual(labels.filter { $0.event == .pinchStart }.count, 3)
        XCTAssertEqual(labels.filter { $0.event == .pinchEnd }.count, 3)
        XCTAssertTrue(labels.allSatisfy { $0.side == .right })
        XCTAssertEqual(labels.map(\.event.rawValue), ["pinchStart", "pinchEnd", "pinchStart", "pinchEnd", "pinchStart", "pinchEnd"])
        let score = ReplayScore.score(trace, replayed: ReplayDriver.replay(trace))
        XCTAssertEqual(score.missedOnsets, 0)
        XCTAssertEqual(score.missedReleases, 0)
        XCTAssertEqual(score.falsePinches, 0)
        XCTAssertEqual(score.onsetLatenciesMs.count, 3)
        // The solver's three-result debounce at 20 Hz plus the 80 ms delay, against an exact label: between 100 and 500 ms.
        XCTAssertTrue(score.onsetLatenciesMs.allSatisfy { $0 > 100 && $0 < 500 }, "\(score.onsetLatenciesMs)")
        let quiet = TraceExport.trace(scenario("wave_no_pinch"), config: config())
        XCTAssertTrue(quiet.labels.isEmpty)
    }

    func testHeaderAndContent() {
        let t = TraceExport.trace(scenario("static_hold"), config: config(9))
        XCTAssertEqual(t.header.format, "afterglow-trace/1")
        XCTAssertTrue(t.header.synthetic)
        XCTAssertEqual(t.header.seed, 9)
        XCTAssertEqual(t.header.scenario, "static_hold")
        XCTAssertEqual(t.header.detectorHz, 20)
        XCTAssertEqual(t.header.width, 1920)
        XCTAssertNotNil(t.frames[0].depthSummary)
        XCTAssertNil(TraceExport.trace(scenario("static_hold"), config: config(9, lidar: false)).frames[0].depthSummary)
        // Stored precision: landmarks in tenths of a pixel.
        for f in t.frames { for h in f.hands { for p in h.landmarks { XCTAssertEqual(p, TraceFixed.quantize(p, 1)) } } }
        // The WebXR profile is carried in the header so a replay uses four results.
        var web = config(); web.webxr = true
        XCTAssertEqual(TraceExport.trace(scenario("pinch_hold_drag"), config: web).header.pinchStartResults, 4)
        // Only the keys of the documented schema, and no image data anywhere.
        let text = String(decoding: TraceEncoder.encode(t), as: UTF8.self)
        for line in text.split(separator: "\n").dropFirst() {
            let o = try! JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
            XCTAssertTrue(Set(o.keys).isSubset(of: ["type", "t", "dl", "pose", "track", "thermal", "depth", "hands", "fused", "gt", "ev", "hand"]), "\(o.keys)")
        }
    }

    func testSimTraceStatisticsAreSane() {
        let t = TraceExport.trace(scenario("static_hold"), config: config())
        let s = TraceStats.compute(t)
        XCTAssertEqual(s.resultRateHz, 20, accuracy: 0.3)
        XCTAssertGreaterThan(s.arrivalDelayMs.median, 60)
        XCTAssertLessThan(s.arrivalDelayMs.median, 100)
        XCTAssertEqual(s.captureIntervalMs.median, 50, accuracy: 1)
        XCTAssertGreaterThan(s.jitterSpans, 0, "a held hand has stationary spans")
        XCTAssertTrue(s.jitterBands.allSatisfy { $0.power != nil && $0.power! > 0 })
    }

    func testBytesPerMinute() {
        // Measured at the sim's 20 Hz, with the recorder's lines (no fused output, no ground truth).
        for (name, hands) in [("static_hold", 1), ("two_hand_cross", 2)] {
            var t = TraceExport.trace(scenario(name), config: config())
            for i in t.entries.indices { if case .frame(var f) = t.entries[i] { f.fused = nil; f.truth = nil; t.entries[i] = .frame(f) } }
            let bytes = TraceEncoder.encode(t).count
            let seconds = t.frames.last!.captureTime - t.frames[0].captureTime
            let perMinute = Double(bytes) / seconds * 60
            print("trace size \(name) (\(hands) hand(s), recorder lines): \(Int(perMinute)) bytes/min")
            XCTAssertLessThan(perMinute, 1_000_000, name)
        }
    }

    func testAScenarioPackExportsEveryScenario() {
        let pack = TraceExport.pack(seed: 1, scenarios: Array(Scenarios.all.prefix(3)))
        XCTAssertEqual(pack.count, 3)
        XCTAssertTrue(pack.allSatisfy { !$0.frames.isEmpty })
    }

    // MARK: the committed golden

    static let goldenDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("AfterglowTrackingCoreTests/Resources")

    /// A short synthetic pinch, made by the sim at 10 Hz: landmarks and pose only (no depth, no fused output, no ground truth).
    static func goldenTrace() -> HandTrace {
        let s = Scenario(name: "golden_pinch", duration: 2.2,
                         hands: [HandScript(id: 0, isRight: true) { t in Scenarios.pose(0.04 * sinf(Float(t)), 0.02, gap: Ramp.gap(t, [0.6...1.4])) }],
                         note: "golden")
        var c = RunConfig(seed: 5)
        c.detectorHz = 10
        var trace = TraceExport.trace(s, config: c)
        for i in trace.entries.indices { if case .frame(var f) = trace.entries[i] { f.fused = nil; f.truth = nil; trace.entries[i] = .frame(f) } }
        return trace
    }

    /// `AFTERGLOW_UPDATE_GOLDEN=1 swift test --filter testRegenerateTheGolden` rewrites the committed files (and says why in the commit).
    func testRegenerateTheGolden() throws {
        let trace = Self.goldenTrace()
        XCTAssertTrue(trace.frames.contains { $0.hands.isEmpty == false })
        guard ProcessInfo.processInfo.environment["AFTERGLOW_UPDATE_GOLDEN"] == "1" else { return }
        try FileManager.default.createDirectory(at: Self.goldenDir, withIntermediateDirectories: true)
        try TraceEncoder.encode(trace).write(to: Self.goldenDir.appendingPathComponent("golden-hands-v1.jsonl"))
        try Data(ReplayDriver.digest(ReplayDriver.replay(trace)).utf8).write(to: Self.goldenDir.appendingPathComponent("golden-hands-v1.expected.txt"))
    }
}
