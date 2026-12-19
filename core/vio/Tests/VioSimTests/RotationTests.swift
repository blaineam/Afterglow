// The rotation-only filter (plan M2), through the C ABI on simulated devices. Short runs here;
// the five-minute sweep and its exit target are `Tools/vio_score.sh run --tracker rotation`.
import XCTest
@testable import VioSim

final class RotationTests: XCTestCase {
    func index(_ name: String) -> Int { Suite.rotationScenarios.firstIndex { $0.name == name }! }
    func run(_ name: String, seed: UInt64, duration: Double = 45) -> (SimRun, ReplayResult, Metrics) {
        let sim = Simulator.run(Suite.config(tracker: .rotation, scenario: index(name), seed: seed, duration: duration))
        let r = Replay.run(sim.trace, tracker: .rotation)!
        return (sim, r, Scorer.score(r, groundTruth: sim.trace.groundTruth, truth: sim.trace.header.truth))
    }

    /// A random phone, seated and looking around: heading held, time offset and gyro bias found.
    func testHoldsHeadingAndFindsTimeOffsetAndBias() throws {
        let (sim, r, m) = run("rot_room_seated", seed: 1)
        XCTAssertLessThan(try XCTUnwrap(m.yawEndDeg), 0.5)
        XCTAssertLessThan(try XCTUnwrap(m.yawMaxDeg), 2.0)
        XCTAssertLessThan(try XCTUnwrap(m.tiltRmsDeg), 1.5)
        XCTAssertLessThan(try XCTUnwrap(m.tdErrorMs, "the time offset is reported"), 5.0)
        XCTAssertEqual(m.lossCount, 0)
        XCTAssertFalse(m.positionEstimated, "a rotation tracker claims no position")
        XCTAssertTrue(r.poses.allSatisfy { $0.p == .zero })
        let c = r.calibration
        XCTAssertGreaterThan(abs(sim.device.tdS), 0.005, "the device has an offset worth finding")
        let bias = try XCTUnwrap(c.gyroBias)
        XCTAssertLessThan(length(bias - sim.device.gyroBias), 2.5e-3, "rad/s; the true bias also walks a little")
        XCTAssertGreaterThan(length(sim.device.gyroBias), 4e-3)
        XCTAssertGreaterThan(c.keyframes, 2)
        XCTAssertGreaterThan(c.loopClosures, 0, "views are re-found after looking away")
        XCTAssertEqual(c.relocalisations, 0)
    }

    /// The same trace through the gyro alone drifts: the camera is what holds the heading.
    func testTheCameraIsWhatHoldsTheHeading() throws {
        let sim = Simulator.run(Suite.config(tracker: .rotation, scenario: index("rot_room_seated"), seed: 1, duration: 45))
        let gyro = Scorer.score(Replay.run(sim.trace, tracker: .deadReckoning)!, groundTruth: sim.trace.groundTruth, truth: sim.trace.header.truth)
        let both = Scorer.score(Replay.run(sim.trace, tracker: .rotation)!, groundTruth: sim.trace.groundTruth, truth: sim.trace.header.truth)
        XCTAssertGreaterThan(try XCTUnwrap(gyro.yawEndDeg), 5 * (try XCTUnwrap(both.yawEndDeg)))
        XCTAssertGreaterThan(try XCTUnwrap(gyro.yawEndDeg), 2.0)
    }

    /// Two hands moving in view the whole time are not the world.
    func testHandsInViewDoNotTurnTheHeading() throws {
        let (sim, _, m) = run("rot_room_seated_hands", seed: 2)
        XCTAssertTrue(sim.config.hands)
        XCTAssertLessThan(try XCTUnwrap(m.yawEndDeg), 0.5)
        XCTAssertLessThan(try XCTUnwrap(m.tdErrorMs), 5.0)
        XCTAssertEqual(m.lossCount, 0)
    }

    /// The head translating (standing sway) and fast turns.
    func testTranslationAndFastTurns() throws {
        let (_, _, sway) = run("rot_room_standing", seed: 3)
        XCTAssertLessThan(try XCTUnwrap(sway.yawEndDeg), 0.5)
        let (_, _, turns) = run("rot_room_fast_turns", seed: 1)
        XCTAssertLessThan(try XCTUnwrap(turns.yawEndDeg), 0.5)
        XCTAssertLessThan(try XCTUnwrap(turns.tdErrorMs), 5.0)
    }

    /// Nothing depends on a rate: the same device at a quarter and at twice the frame rate, and
    /// at a slow and a fast IMU, without a setting changed.
    func testNoRateIsAssumed() throws {
        for (frameHz, imuHz) in [(15.0, 100.0), (30.0, 400.0), (60.0, 800.0), (24.0, 1000.0)] {
            var d = Device.random(seed: 77)
            d.frameRateHz = frameHz
            d.imuRateHz = imuHz
            let sim = Simulator.run(SimConfig(scene: .room, motion: .seatedLook, duration: 45, seed: 9, device: d))
            let r = Replay.run(sim.trace, tracker: .rotation)!
            let m = Scorer.score(r, groundTruth: sim.trace.groundTruth, truth: sim.trace.header.truth)
            XCTAssertLessThan(try XCTUnwrap(m.yawEndDeg), 0.5, "\(frameHz) Hz frames, \(imuHz) Hz IMU")
            XCTAssertLessThan(try XCTUnwrap(m.tdErrorMs, "\(frameHz) Hz frames, \(imuHz) Hz IMU"), 5.0, "\(frameHz) Hz frames, \(imuHz) Hz IMU")
        }
    }

    /// With the head still there is nothing to see a time offset with: none is claimed.
    func testNoTimeOffsetIsClaimedWithoutMotion() throws {
        let (_, r, m) = run("rot_room_still", seed: 1, duration: 30)
        XCTAssertNil(m.tdErrorMs)
        XCTAssertNil(r.calibration.tdS)
        XCTAssertLessThan(try XCTUnwrap(m.yawEndDeg), 0.5)
    }

    func testReplayIsBitIdentical() {
        let sim = Simulator.run(Suite.config(tracker: .rotation, scenario: index("rot_room_seated_hands"), seed: 4, duration: 12))
        let a = Replay.run(sim.trace, tracker: .rotation)!, b = Replay.run(sim.trace, tracker: .rotation)!
        XCTAssertEqual(a.encoded(), b.encoded())
        XCTAssertTrue(a.encoded().contains("\"visualScale\""))
    }

    /// Hands are extra features only: a run without them is the run it was before they existed
    /// (the first suite's baseline pins that), and a run with them sees more features.
    func testHandsOnlyAddFeatures() {
        func features(_ hands: Bool) -> Int {
            let t = Simulator.run(SimConfig(scene: .room, motion: .seatedLook, duration: 3, seed: 5, hands: hands, device: Device.ideal())).trace
            return t.events.reduce(0) { if case .frame(let f) = $1 { return $0 + f.features.count } else { return $0 } }
        }
        XCTAssertGreaterThan(features(true), features(false))
    }

    func testSuiteAndCommittedBaseline() throws {
        XCTAssertGreaterThanOrEqual(Suite.rotationScenarios.count * Suite.defaultSeeds.count, 40, "the sweep is at least 40 seeded runs")
        XCTAssertTrue(Suite.rotationScenarios.allSatisfy { $0.duration == 300 })
        XCTAssertTrue(Suite.rotationScenarios.contains { $0.hands })
        XCTAssertEqual(Set(Suite.rotationScenarios.map(\.name)).count, Suite.rotationScenarios.count)
        let url = TraceReplayTests.resources.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Baselines/vio-rotation-baseline.json")
        let b = JSON.parse(Substring(try String(contentsOf: url, encoding: .utf8)))!
        XCTAssertEqual(b["format"]?.string, Suite.baselineFormat)
        XCTAssertEqual(b["tracker"]?.string, TrackerKind.rotation.rawValue)
        XCTAssertEqual(b["seeds"]?.array?.compactMap(\.int).map(UInt64.init), Suite.defaultSeeds)
        guard case .object(let s)? = b["scenarios"] else { return XCTFail() }
        XCTAssertEqual(s.keys.sorted(), Suite.rotationScenarios.map(\.name).sorted())
        for (_, v) in s {
            XCTAssertNotNil(v["yawEndDeg"]?["worst"]?.double)
            XCTAssertNil(v["ateM"], "position is not gated for a tracker that reports none")
        }
    }
}
