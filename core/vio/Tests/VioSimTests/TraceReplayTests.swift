// The trace format, deterministic replay, metrics, baseline and gate.
import XCTest
@testable import VioSim

final class TraceReplayTests: XCTestCase {
    static let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Resources")
    func resource(_ name: String) throws -> String { try String(contentsOf: Self.resources.appendingPathComponent(name), encoding: .utf8) }
    func sim(_ scene: SceneKind = .room, _ motion: MotionKind = .seatedLook, duration: Double = 4, seed: UInt64 = 1, device: Device? = nil, thermal: Bool = false) -> SimRun {
        Simulator.run(SimConfig(scene: scene, motion: motion, duration: duration, seed: seed, thermalRamp: thermal, device: device))
    }

    // MARK: Format

    func testTraceRoundTripsBitForBit() throws {
        for seed in [1, 2, 3] as [UInt64] {
            var trace = sim(.near, .mixed, duration: 3, seed: seed, thermal: true).trace
            trace.events.insert(.cost(t: 5, ns: 1_234_567), at: 0)
            let text = trace.encoded()
            let back = try VioTrace.decode(text)
            XCTAssertEqual(back, trace, "every double and stamp survives")
            XCTAssertEqual(back.encoded(), text)
        }
        // Awkward doubles survive too.
        let odd = [0.1, -0.0, 1e-300, 5e-324, 1.7976931348623157e308, 3, -2.5e15, 1.0000000000000002, 123456789.12345679]
        var t = sim(duration: 0.6).trace
        t.events = [.imu(ImuSample(t: 1, gyro: V3(odd[0], odd[1], odd[2]), accel: V3(odd[3], odd[4], odd[5]))),
                    .imu(ImuSample(t: 2, gyro: V3(odd[6], odd[7], odd[8]), accel: .zero))]
        let back = try VioTrace.decode(t.encoded())
        guard case .imu(let s) = back.events[0], case .imu(let s2) = back.events[1] else { return XCTFail() }
        let got = [s.gyro.x, s.gyro.y, s.gyro.z, s.accel.x, s.accel.y, s.accel.z, s2.gyro.x, s2.gyro.y, s2.gyro.z]
        XCTAssertEqual(got.map(\.bitPattern), odd.map(\.bitPattern))
    }

    func testMalformedTracesAreRefusedWithTheLine() throws {
        let good = sim(.lowTexture, .still, duration: 0.6).trace.encoded()
        var lines = good.split(separator: "\n").map(String.init)
        func err(_ text: String) -> TraceError? { do { _ = try VioTrace.decode(text); return nil } catch { return error as? TraceError } }
        XCTAssertNil(err(good))
        XCTAssertEqual(err("")?.line, 1)
        XCTAssertEqual(err("{\"type\":\"imu\",\"t\":1,\"g\":[0,0,0],\"a\":[0,0,0]}\n")?.line, 1, "no header")
        XCTAssertEqual(err(good.replacingOccurrences(of: "afterglow-trace/1", with: "afterglow-trace/2"))?.line, 1)
        XCTAssertEqual(err(good.replacingOccurrences(of: "\"slice\":\"vio\"", with: "\"slice\":\"hands\""))?.message, "not the vio slice")
        XCTAssertEqual(err(lines[0] + "\n{\"type\":\"mystery\",\"t\":3}\n")?.message, "unknown type mystery")
        XCTAssertEqual(err(lines[0] + "\n{\"type\":\"imu\",\"t\":3,\"g\":[0,0],\"a\":[0,0,0]}\n")?.line, 2)
        XCTAssertEqual(err(lines[0] + "\n{\"type\":\"imu\",\"t\":3.5,\"g\":[0,0,0],\"a\":[0,0,0]}\n")?.message, "no integer t")
        XCTAssertEqual(err(lines[0] + "\n{\"type\":\"frame\",\"t\":3,\"exp\":0,\"f\":[1,2]}\n")?.message, "bad frame")
        XCTAssertEqual(err(lines[0] + "\n{\"type\":\"gt\",\"t\":3,\"p\":[0,0,0],\"q\":[0,0,0,2]}\n")?.message, "bad gt")
        XCTAssertEqual(err(lines[0] + "\n{\"type\":\"thermal\",\"t\":3,\"level\":4}\n")?.message, "bad thermal")
        XCTAssertEqual(err(lines[0] + "\n{\"type\":\"imu\",\"t\":3,\"g\":[0,0,0],\"a\":[0,0,nan]}\n")?.line, 2)
        XCTAssertEqual(err(lines[0] + "\n{\"type\":\"imu\",\"t\":3,\"g\":[0,0,0],\"a\":[0,0,0]} trailing\n")?.line, 2)
        // Time running backwards inside a stream.
        let firstImu = lines.firstIndex { $0.contains("\"imu\"") }!
        lines.append(lines[firstImu])
        XCTAssertEqual(err(lines.joined(separator: "\n"))?.message, "imu time does not advance")
    }

    // MARK: Replay

    func testReplayIsBitIdenticalAndTheSameFromMemoryAndFromFile() throws {
        for (seed, motion) in [(1, MotionKind.walk), (2, .fastTurns), (3, .mixed)] as [(UInt64, MotionKind)] {
            let trace = sim(.room, motion, duration: 5, seed: seed, thermal: seed == 2).trace
            let a = Replay.run(trace)!.encoded(), b = Replay.run(trace)!.encoded()
            XCTAssertEqual(a, b, "two replays, same bytes")
            let fromText = Replay.run(try VioTrace.decode(trace.encoded()))!.encoded()
            XCTAssertEqual(a, fromText, "the file form loses nothing the tracker can see")
            XCTAssertGreaterThan(a.split(separator: "\n").count, 100)
        }
    }

    func testReplayNeverShowsTheTrackerGroundTruth() {
        let trace = sim(duration: 3, seed: 4).trace
        var blind = trace
        blind.events.removeAll { if case .groundTruth = $0 { return true } else { return false } }
        blind.header.truth = nil
        XCTAssertEqual(Replay.run(trace)!.encoded(), Replay.run(blind)!.encoded())
    }

    /// The committed golden trace replays to the committed output: bit-identical between two runs
    /// here, and within 1e-9 of the stored numbers (the tolerance covers other architectures and
    /// maths libraries; on the machine that wrote it the bytes are equal).
    func testGoldenTraceReplaysToTheStoredOutput() throws {
        let trace = try VioTrace.decode(try resource("golden-vio-v1.jsonl"))
        let out = Replay.run(trace)!.encoded()
        XCTAssertEqual(out, Replay.run(trace)!.encoded())
        let want = try resource("golden-vio-v1.expected.jsonl").split(separator: "\n"), got = out.split(separator: "\n")
        XCTAssertEqual(got.count, want.count)
        XCTAssertGreaterThan(got.count, 40)
        func numbers(_ j: JSON) -> [Double] {
            switch j {
            case .int(let i): return [Double(i)]
            case .number(let d): return [d]
            case .array(let a): return a.flatMap(numbers)
            case .object(let o): return o.keys.sorted().flatMap { numbers(o[$0]!) }
            default: return []
            }
        }
        for (g, w) in zip(got, want) {
            let a = numbers(JSON.parse(g)!), b = numbers(JSON.parse(w)!)
            XCTAssertEqual(a.count, b.count)
            for (x, y) in zip(a, b) { XCTAssertEqual(x, y, accuracy: 1e-9 * max(1, abs(y))) }
        }
        XCTAssertNotNil(trace.header.truth)
        XCTAssertGreaterThan(trace.groundTruth.count, 40)
    }

    // MARK: End to end: the physics agree

    /// A perfect sensor through the whole loop (simulator, trace text, replay, C ABI, integrator,
    /// scorer): dead reckoning must then be nearly exact. If the simulator's IMU, gravity, axes
    /// or ground truth disagreed with the tracker's conventions this would be metres, not millimetres.
    func testIdealSensorsMakeDeadReckoningNearlyExact() throws {
        for motion in [MotionKind.seatedLook, .fastTurns, .walk, .mixed] {
            var d = Device.ideal(frameRateHz: 30, imuRateHz: 800)
            d.tdS = 0.02; d.epochNs = 3_000_000_000_000
            // Dead reckoning assumes the first quarter second is at rest; give it that, so what is
            // left is only whether the two sides agree on the physics.
            var cfg = SimConfig(scene: .room, motion: motion, duration: 8, seed: 5, device: d)
            cfg.quietStart = 0.4
            let run = Simulator.run(cfg)
            let trace = try VioTrace.decode(run.trace.encoded())
            let m = Scorer.score(Replay.run(trace)!, groundTruth: trace.groundTruth, truth: trace.header.truth)
            XCTAssertGreaterThan(m.frames, 200)
            print("ideal sensors, \(motion): ATE \(m.ateM) m, RPE \(m.rpeTransM) m / \(m.rpeRotDeg) deg, yaw drift \(m.yawDriftDegPerMin) deg/min")
            XCTAssertLessThan(m.ateM, 0.0005, "\(motion) ATE \(m.ateM)")
            XCTAssertLessThan(m.rpeTransM, 0.0005, "\(motion) RPE \(m.rpeTransM)")
            XCTAssertLessThan(m.rpeRotDeg, 0.002, "\(motion) RPE rotation \(m.rpeRotDeg)")
            XCTAssertLessThan(m.yawDriftDegPerMin, 0.05, "\(motion) yaw drift \(m.yawDriftDegPerMin)")
            XCTAssertEqual(m.lossCount, 0)
            XCTAssertLessThan(m.initS, 0.35)
            XCTAssertLessThan(m.imuRateErrorPct!, 0.01); XCTAssertLessThan(m.frameRateErrorPct!, 0.01)
            XCTAssertNil(m.tdErrorMs, "dead reckoning has no time-offset estimate and must not pretend to")
            if motion == .walk { XCTAssertLessThan(m.scaleErrorPct!, 0.5) }
        }
    }

    /// And real sensors make it bad: the baseline is honest about open-loop drift.
    func testRealSensorsMakeDeadReckoningDrift() {
        let run = sim(.room, .seatedLook, duration: 15, seed: 2)
        let m = Scorer.score(Replay.run(run.trace)!, groundTruth: run.trace.groundTruth, truth: run.trace.header.truth)
        XCTAssertGreaterThan(m.ateM, 0.5)
        XCTAssertLessThan(m.imuRateErrorPct!, 0.5); XCTAssertLessThan(m.frameRateErrorPct!, 1.5)
    }

    // MARK: Metrics on hand-built cases

    func handBuilt(_ transformEstimate: (Int, GroundTruthPose) -> (V3, Quat)) -> Metrics {
        var gt: [GroundTruthPose] = [], poses: [PoseSample] = []
        for i in 0...300 {   // 30 s at 10 Hz, a helix with a turning head
            let t = Double(i) * 0.1
            let g = GroundTruthPose(t: Int64(i) * 100_000_000, p: V3(cos(t * 0.5), sin(t * 0.5), 0.05 * t), q: Quat(yaw: 0.3 * t, pitch: 0.2 * sin(t), roll: 0.1))
            let (p, q) = transformEstimate(i, g)
            gt.append(g); poses.append(PoseSample(t: g.t, p: p, q: q, v: .zero, health: .good))
        }
        return Scorer.score(ReplayResult(tracker: .deadReckoning, poses: poses, calibration: CalibrationEstimate()), groundTruth: gt, truth: nil)
    }

    func testPerfectEstimateScoresZero() {
        let m = handBuilt { _, g in (g.p, g.q) }
        XCTAssertEqual(m.frames, 301); XCTAssertEqual(m.durationS, 30, accuracy: 1e-9)
        XCTAssertLessThan(m.ateM, 1e-9); XCTAssertLessThan(m.rpeTransM, 1e-9); XCTAssertLessThan(m.rpeRotDeg, 1e-5)
        XCTAssertLessThan(m.yawDriftDegPerMin, 1e-6); XCTAssertLessThan(m.scaleErrorPct!, 1e-6)
        XCTAssertNil(m.tdErrorMs); XCTAssertNil(m.imuRateErrorPct); XCTAssertNil(m.runtimeUsPerFrame)
    }

    func testAnotherWorldFrameIsNotAnError() {
        // The tracker's world has its own yaw and origin: the same motion expressed there scores zero.
        let w = RigidTransform(q: Quat(yaw: 2.1, pitch: 0, roll: 0), p: V3(5, -3, 2))
        let m = handBuilt { _, g in (w.apply(g.p), (w.q * g.q).normalized) }
        XCTAssertLessThan(m.ateM, 1e-9); XCTAssertLessThan(m.rpeTransM, 1e-9); XCTAssertLessThan(m.yawDriftDegPerMin, 1e-6)
    }

    func testKnownErrorsGiveKnownNumbers() {
        // Path 10% too large about the origin: scale error 10%.
        XCTAssertEqual(handBuilt { _, g in (g.p * 1.1, g.q) }.scaleErrorPct!, 10, accuracy: 1e-6)
        XCTAssertEqual(handBuilt { _, g in (g.p * 0.8, g.q) }.scaleErrorPct!, 20, accuracy: 1e-6)
        // Every other pose 2 cm out along z (the alignment cannot absorb a zig-zag): ATE 1 cm about the mean.
        let zig = handBuilt { i, g in (g.p + V3(0, 0, i % 2 == 0 ? 0.02 : 0), g.q) }
        XCTAssertEqual(zig.ateM, 0.01, accuracy: 2e-4)
        // Heading drifting 2 degrees per minute.
        let drift = handBuilt { i, g in (g.p, (Quat(yaw: -Double(i) * 0.1 / 60 * 2 * .pi / 180, pitch: 0, roll: 0) * g.q).normalized) }
        XCTAssertEqual(drift.yawDriftDegPerMin, 2, accuracy: 1e-6)
        XCTAssertEqual(drift.rpeRotDeg, 2.0 / 60, accuracy: 1e-6)
        // A steady 3 cm/s creep in the body's forward direction: 3 cm over each second.
        var creep = V3.zero
        let m = handBuilt { i, g in if i > 0 { creep += g.q.rotate(V3(0.003, 0, 0)) }; return (g.p + creep, g.q) }
        XCTAssertEqual(m.rpeTransM, 0.03, accuracy: 0.004)
        XCTAssertGreaterThan(m.ateM, 0.05)
    }

    func testLossesInitialisationAndMissingTruthAreCounted() {
        var gt: [GroundTruthPose] = [], poses: [PoseSample] = []
        let health: [Health] = [.initialising, .initialising, .good, .good, .lost, .lost, .good, .lost, .degraded, .good, .good, .good]
        for (i, h) in health.enumerated() {
            let t = Int64(i) * 100_000_000
            gt.append(GroundTruthPose(t: t, p: V3(Double(i), 0, 0), q: .identity))
            poses.append(PoseSample(t: t, p: V3(Double(i), 0, 0), q: .identity, v: .zero, health: h))
        }
        gt.remove(at: 10)   // a frame with no ground truth is skipped, not guessed
        let m = Scorer.score(ReplayResult(tracker: .deadReckoning, poses: poses, calibration: CalibrationEstimate()), groundTruth: gt, truth: nil)
        XCTAssertEqual(m.lossCount, 2)
        XCTAssertEqual(m.frames, 9)
        XCTAssertEqual(m.initS, 0.2, accuracy: 1e-9)
    }

    func testTimeOffsetAndRateErrorsAreScoredWhenATrackerReportsThem() {
        let trace = sim(.lowTexture, .still, duration: 1, seed: 3).trace
        var r = Replay.run(trace)!
        let truth = trace.header.truth!
        r.calibration.tdS = truth.tdS + 0.004
        r.calibration.imuRateHz = truth.imuRateHz * 1.02
        let m = Scorer.score(r, groundTruth: trace.groundTruth, truth: truth)
        XCTAssertEqual(m.tdErrorMs!, 4, accuracy: 1e-9)
        XCTAssertEqual(m.imuRateErrorPct!, 2, accuracy: 1e-9)
        XCTAssertTrue(m.gated.contains { $0.0 == "tdErrorMs" })
    }

    // MARK: Baseline and gate

    func rows(scale: Double = 1) -> [Suite.Row] {
        ["a", "b"].map { name in
            Suite.Row(scenario: name, runs: (1...3).map { i in
                var m = Metrics()
                m.ateM = 0.01 * Double(i) * scale; m.rpeTransM = 0.002 * Double(i); m.rpeRotDeg = 0.1; m.yawDriftDegPerMin = 0.5 * Double(i)
                m.scaleErrorPct = i == 2 ? nil : 1.5; m.frameRateErrorPct = 0.1
                m.initialised = true; m.unscoredPct = 0
                return m
            })
        }
    }

    func testGateIsQuietOnItselfAndLoudOnARegression() {
        let seeds: [UInt64] = [1, 2, 3]
        let base = Suite.baseline(rows(), tracker: .deadReckoning, seeds: seeds)
        XCTAssertEqual(Suite.regressions(rows(), against: base, tracker: .deadReckoning, seeds: seeds), [])
        XCTAssertEqual(Suite.regressions(rows(scale: 1.04), against: base, tracker: .deadReckoning, seeds: seeds), [], "inside 5%")
        XCTAssertEqual(Suite.regressions(rows(scale: 0.5), against: base, tracker: .deadReckoning, seeds: seeds), [], "better is never a failure")
        let worse = Suite.regressions(rows(scale: 1.2), against: base, tracker: .deadReckoning, seeds: seeds)
        XCTAssertEqual(worse.count, 4, "median and worst ATE of both scenarios: \(worse)")
        XCTAssertTrue(worse.allSatisfy { $0.contains("ateM") })
        // A metric that vanishes, a scenario that vanishes, other seeds, another file: all loud.
        var lost = rows(); lost[0].runs = lost[0].runs.map { var m = $0; m.frameRateErrorPct = nil; return m }
        XCTAssertEqual(Suite.regressions(lost, against: base, tracker: .deadReckoning, seeds: seeds), ["a frameRateErrorPct: in the baseline but no longer measured"])
        XCTAssertEqual(Suite.regressions([rows()[0]], against: base, tracker: .deadReckoning, seeds: seeds), ["b: in the baseline but not run"])
        XCTAssertEqual(Suite.regressions(rows(), against: base, tracker: .deadReckoning, seeds: [1, 2, 4]).count, 1)
        XCTAssertEqual(Suite.regressions(rows(), against: "{}", tracker: .deadReckoning, seeds: seeds).count, 1)
        XCTAssertTrue(Suite.table(rows()).contains("ATE m"))
    }

    /// A run that never initialises has nothing scored: it must not count as a perfect run (ATE
    /// and init time 0), or giving up would pass the gate.
    func testNeverInitialisedIsAMissNotAPerfectRun() {
        let seeds: [UInt64] = [1, 2, 3]
        let base = Suite.baseline(rows(), tracker: .deadReckoning, seeds: seeds)
        var gaveUp = rows()
        gaveUp[0].runs[2] = { var m = Metrics(); m.initS = 20; return m }()   // never left "initialising"
        let s = gaveUp[0].summary
        XCTAssertEqual(s.first { $0.name == "neverInitialisedRuns" }?.median, 1, "counted, as a sum")
        XCTAssertNil(gaveUp[0].runs[2].gated.first { $0.0 == "ateM" }, "no ATE of 0")
        XCTAssertEqual(s.first { $0.name == "ateM" }?.worst, 0.02, "the median and worst come from the runs that were scored")
        let bad = Suite.regressions(gaveUp, against: base, tracker: .deadReckoning, seeds: seeds)
        XCTAssertTrue(bad.contains { $0.contains("neverInitialisedRuns") }, "\(bad)")
        XCTAssertTrue(bad.contains { $0.contains("initS") }, "\(bad)")
        // The scorer itself: a still head is never initialised by the 6DoF filter.
        let m = Scorer.score(ReplayResult(tracker: .vio, poses: [PoseSample(t: 1, p: .zero, q: .identity, v: .zero, health: .initialising),
                                                                   PoseSample(t: 2_000_000_001, p: .zero, q: .identity, v: .zero, health: .initialising)],
                                          calibration: CalibrationEstimate(), secondsPerFrame: nil),
                             groundTruth: [GroundTruthPose(t: 1, p: .zero, q: .identity), GroundTruthPose(t: 2_000_000_001, p: .zero, q: .identity)], truth: nil)
        XCTAssertFalse(m.initialised)
        XCTAssertEqual(m.unscoredPct, 100)
        XCTAssertEqual(m.initS, 2, accuracy: 1e-9, "the whole run")
    }

    /// The mutation check: break the tracker's input on purpose and the real gate must go red.
    func testABrokenTrackerTurnsTheGateRed() {
        let index = Suite.scenarios.firstIndex { $0.name == "room_still" }!
        let cfg = Suite.scenarios[index].config(seed: 1, index: index, duration: 6)
        var device = Device.ideal(imuRateHz: 200)
        device.gyroBias = V3(0.002, 0, 0)
        var c = cfg; c.device = device
        func row(_ trace: VioTrace) -> Suite.Row {
            Suite.Row(scenario: "room_still", runs: [Scorer.score(Replay.run(trace)!, groundTruth: trace.groundTruth, truth: trace.header.truth)])
        }
        let good = Simulator.run(c).trace
        let base = Suite.baseline([row(good)], tracker: .deadReckoning, seeds: [1])
        XCTAssertEqual(Suite.regressions([row(good)], against: base, tracker: .deadReckoning, seeds: [1]), [])
        // The mutation: the gyro reads 20% high (as if a scale constant were wrong).
        var broken = good
        broken.events = good.events.map { if case .imu(var s) = $0 { s.gyro *= 1.2; return .imu(s) } else { return $0 } }
        XCTAssertFalse(Suite.regressions([row(broken)], against: base, tracker: .deadReckoning, seeds: [1]).isEmpty)
    }

    func testEveryScenarioRunsAndScoresFiniteNumbers() {
        XCTAssertGreaterThanOrEqual(Suite.scenarios.count, 12)
        XCTAssertEqual(Set(Suite.scenarios.map(\.name)).count, Suite.scenarios.count)
        XCTAssertEqual(Set(Suite.scenarios.map(\.scene)), Set(SceneKind.allCases))
        XCTAssertEqual(Set(Suite.scenarios.map(\.motion)), Set(MotionKind.allCases))
        XCTAssertTrue(Set(Suite.defaultSeeds).isDisjoint(with: Suite.heldOutSeeds))
        XCTAssertTrue(Set(Suite.freshSeeds).isDisjoint(with: Suite.defaultSeeds + Suite.heldOutSeeds + (6...15).map(UInt64.init)), "never tuned on")
        for (i, s) in Suite.scenarios.enumerated() {
            let trace = Simulator.run(s.config(seed: 1, index: i, duration: 2.5)).trace
            let m = Scorer.score(Replay.run(trace)!, groundTruth: trace.groundTruth, truth: trace.header.truth)
            XCTAssertGreaterThan(m.frames, 20, s.name)
            for (name, v) in m.gated { XCTAssertTrue(v.isFinite, "\(s.name) \(name)") }
        }
    }

    /// The committed baseline matches this code's scenario list and seeds (the numbers themselves
    /// are checked by `Tools/vio_score.sh check`, in release mode).
    func testCommittedBaselineNamesTheCurrentSuite() throws {
        let url = Self.resources.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Baselines/vio-baseline.json")
        let b = JSON.parse(Substring(try String(contentsOf: url, encoding: .utf8)))!
        XCTAssertEqual(b["format"]?.string, Suite.baselineFormat)
        XCTAssertEqual(b["tracker"]?.string, TrackerKind.deadReckoning.rawValue)
        XCTAssertEqual(b["seeds"]?.array?.compactMap(\.int).map(UInt64.init), Suite.defaultSeeds)
        guard case .object(let s)? = b["scenarios"] else { return XCTFail() }
        XCTAssertEqual(s.keys.sorted(), Suite.scenarios.map(\.name).sorted())
        for (_, v) in s { XCTAssertNotNil(v["ateM"]?["median"]?.double); XCTAssertNotNil(v["frameRateErrorPct"]?["worst"]?.double) }
    }
}
