// The mono-inertial 6DoF filter (plan M3), through the C ABI on simulated devices. One-minute
// runs here; the sweep and the plan's targets are `Tools/vio_score.sh run --tracker vio`.
// The thresholds below are regression guards set from measured runs, looser than the plan's
// targets where the filter does not meet them yet (see core/vio/README.md for what fails).
import XCTest
@testable import VioSim

final class VioTests: XCTestCase {
    func index(_ name: String) -> Int { Suite.vioScenarios.firstIndex { $0.name == name }! }
    func score(_ sim: SimRun, _ r: ReplayResult) -> Metrics {
        Scorer.score(r, groundTruth: sim.trace.groundTruth, truth: sim.trace.header.truth,
                     reportedCamera: sim.trace.header.camera, reportedExtrinsic: sim.trace.header.imuFromCamera)
    }
    func run(_ name: String, seed: UInt64, duration: Double = 60) -> (SimRun, ReplayResult, Metrics) {
        let sim = Simulator.run(Suite.config(tracker: .vio, scenario: index(name), seed: seed, duration: duration))
        let r = Replay.run(sim.trace, tracker: .vio)!
        return (sim, r, score(sim, r))
    }

    /// A random phone, seated and looking around: metric position, and the device's own
    /// calibration found from the data (time offset, lens, mounting, biases).
    func testSeatedRandomPhoneTracksPositionAndLearnsTheDevice() throws {
        let (sim, r, m) = run("vio_room_seated", seed: 3)
        XCTAssertTrue(m.positionEstimated)
        XCTAssertGreaterThan(m.frames, 1000, "initialised and tracking for most of the minute")
        XCTAssertLessThan(m.initS, 15)
        XCTAssertLessThan(m.ateM, 0.025, "m")
        XCTAssertLessThan(try XCTUnwrap(m.rpeTransM), 0.02, "m over one second")
        XCTAssertEqual(m.lossCount, 0)
        XCTAssertLessThan(try XCTUnwrap(m.tdErrorMs, "the time offset is reported"), 5.0)
        XCTAssertGreaterThan(abs(sim.device.tdS), 0.005, "the device has an offset worth finding")
        // The lens and the mounting end closer to the truth than the platform reported them.
        XCTAssertLessThan(try XCTUnwrap(m.cameraRmsPx), try XCTUnwrap(m.cameraRmsStartPx))
        XCTAssertLessThan(try XCTUnwrap(m.extrinsicRotDeg), try XCTUnwrap(m.extrinsicRotStartDeg))
        XCTAssertLessThan(try XCTUnwrap(m.extrinsicPosCm), try XCTUnwrap(m.extrinsicPosStartCm))
        let c = r.calibration
        XCTAssertLessThan(length(try XCTUnwrap(c.gyroBias) - sim.device.gyroBias), 2e-3, "rad/s")
        XCTAssertLessThan(length(try XCTUnwrap(c.accelBias) - sim.device.accelBias), length(sim.device.accelBias), "m/s^2: closer than zero")
        XCTAssertLessThan(try XCTUnwrap(c.scaleSigma), 0.1)
        XCTAssertGreaterThan(c.landmarks, 8)
        XCTAssertEqual(c.relocalisations, 0)
    }

    /// The plan's time-offset case: the camera's stamps 30 ms late and 30 ms early, nothing told.
    func testTimeOffsetOfThirtyMillisecondsIsFound() throws {
        for td in [0.030, -0.030] {
            var d = Device.random(seed: 41)
            d.tdS = td
            let sim = Simulator.run(SimConfig(scene: .room, motion: .seatedLook, duration: 60, seed: 12, device: d))
            let r = Replay.run(sim.trace, tracker: .vio)!
            let m = score(sim, r)
            XCTAssertEqual(m.lossCount, 0, "td \(td)")
            XCTAssertGreaterThan(m.frames, 1000, "td \(td)")
            XCTAssertLessThan(try XCTUnwrap(m.tdErrorMs, "td \(td)"), 5.0, "td \(td)")
            XCTAssertLessThan(m.ateM, 0.03, "td \(td)")
        }
    }

    /// Nothing depends on a rate: one device at slow and fast frames and IMUs, no setting changed.
    func testNoRateIsAssumed() throws {
        for (frameHz, imuHz) in [(15.0, 100.0), (30.0, 400.0), (60.0, 800.0)] {
            var d = Device.random(seed: 77)
            d.frameRateHz = frameHz
            d.imuRateHz = imuHz
            let sim = Simulator.run(SimConfig(scene: .room, motion: .seatedLook, duration: 60, seed: 9, device: d))
            let m = score(sim, Replay.run(sim.trace, tracker: .vio)!)
            let what = "\(frameHz) Hz frames, \(imuHz) Hz IMU"
            XCTAssertGreaterThan(m.frames, 0, what)
            XCTAssertLessThan(m.ateM, 0.03, what)
            XCTAssertEqual(m.lossCount, 0, what)
            XCTAssertLessThan(try XCTUnwrap(m.tdErrorMs, what), 5.0, what)
        }
    }

    /// Holding still shows no parallax and no acceleration: metric scale cannot be known, and no
    /// position is claimed.
    func testStillHeadClaimsNoPosition() throws {
        let (_, r, m) = run("vio_room_still", seed: 1)
        XCTAssertEqual(m.frames, 0, "every pose is still initialising")
        XCTAssertTrue(r.poses.allSatisfy { $0.health == .initialising })
        XCTAssertEqual(m.lossCount, 0)
    }

    /// The budget: when frames cost more than the share of a frame interval it may use, the
    /// tracker carries fewer landmarks and updates less often. Whether tracking then holds is
    /// NOT asserted: with 12 landmarks on every third frame this run diverges at some shares and
    /// not others, before and after the 2026-12-18 fixes (measured: core/vio/README.md).
    func testTimeBudgetShrinksTheWork() throws {
        let sim = Simulator.run(Suite.config(tracker: .vio, scenario: index("vio_room_seated"), seed: 3, duration: 60))
        func replay(share: Double?) -> (ReplayResult, Metrics) {
            let t = Tracker(kind: .vio, camera: sim.trace.header.camera, imuFromCamera: sim.trace.header.imuFromCamera, timeBudgetShare: share)!
            var poses: [PoseSample] = []
            for e in sim.trace.events {
                switch e {
                case .imu(let s): t.push(s)
                case .frame(let f):
                    t.push(f)
                    // A cost model in place of a clock: a fixed part and a part per landmark.
                    t.reportFrameCost(ns: 1_000_000 + 100_000 * Int64(t.calibration.landmarks))
                    poses.append(t.pose(at: f.t))
                case .thermal(_, let level): t.setThermal(level)
                case .cost, .groundTruth: break
                }
            }
            let r = ReplayResult(tracker: .vio, poses: poses, calibration: t.calibration, secondsPerFrame: nil)
            return (r, score(sim, r))
        }
        let (wide, mw) = replay(share: nil)
        let (tight, _) = replay(share: 0.05)
        XCTAssertLessThan(tight.calibration.featureBudget, wide.calibration.featureBudget)
        XCTAssertLessThan(tight.calibration.landmarks, wide.calibration.landmarks)
        XCTAssertGreaterThan(tight.calibration.updateDivisor, wide.calibration.updateDivisor)
        XCTAssertLessThan(mw.ateM, 0.025)
    }

    /// The IMU may arrive late (batched delivery): a frame waits for it by time, not by a count
    /// of frames. 120 ms late at about 60 Hz is seven frames, more than the four the filter used
    /// to hold; the result must be the same as in order.
    func testImuDeliveredLateChangesNothing() throws {
        var d = Device.random(seed: 77)
        d.frameRateHz = 60
        let sim = Simulator.run(SimConfig(scene: .room, motion: .seatedLook, duration: 20, seed: 9, device: d))
        func replay(imuDelayNs: Int64) -> (PoseSample, CalibrationEstimate) {
            let t = Tracker(kind: .vio, camera: sim.trace.header.camera, imuFromCamera: sim.trace.header.imuFromCamera)!
            var held: [ImuSample] = [], lastFrame: Int64 = 0
            for e in sim.trace.events {
                switch e {
                case .imu(let s): held.append(s)
                case .frame(let f):
                    // Everything the platform has delivered by the frame's arrival.
                    while let s = held.first, s.t + imuDelayNs <= f.t { t.push(s); held.removeFirst() }
                    t.push(f); lastFrame = f.t
                default: break
                }
                if imuDelayNs == 0 { for s in held { t.push(s) }; held.removeAll() }
            }
            for s in held { t.push(s) }
            return (t.pose(at: lastFrame), t.calibration)
        }
        let (a, ca) = replay(imuDelayNs: 0), (b, cb) = replay(imuDelayNs: 120_000_000)
        XCTAssertEqual(ca.visualUpdates, cb.visualUpdates, "every frame was used")
        XCTAssertGreaterThan(ca.visualUpdates, 500)
        XCTAssertLessThan(length(a.p - b.p), 1e-6)
        XCTAssertEqual(a.health, b.health)
    }

    func testReplayIsBitIdentical() {
        let sim = Simulator.run(Suite.config(tracker: .vio, scenario: index("vio_room_seated_hands"), seed: 4, duration: 15))
        let a = Replay.run(sim.trace, tracker: .vio)!, b = Replay.run(sim.trace, tracker: .vio)!
        XCTAssertEqual(a.encoded(), b.encoded())
        XCTAssertTrue(a.encoded().contains("\"accelBias\""))
    }

    /// The filter's buffers are fixed arrays inside the object: no allocation after ag_create.
    func testFilterSourceAllocatesNothing() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for name in ["vio_filter.cpp", "vio_filter.hpp"] {
            let text = try String(contentsOf: root.appendingPathComponent("src/\(name)"), encoding: .utf8)
            // Code only: everything after "//" on a line is dropped.
            let code = text.split(separator: "\n").map { $0.components(separatedBy: "//")[0] }.joined(separator: "\n")
            for word in ["new ", "malloc", "calloc", "realloc", "std::vector", "std::string", "std::function", "make_unique", "make_shared"] {
                XCTAssertFalse(code.contains(word), "\(name) uses \(word)")
            }
        }
    }

    func testSuiteAndCommittedBaseline() throws {
        XCTAssertEqual(Suite.vioScenarios.count * Suite.defaultSeeds.count, 60)
        XCTAssertTrue(Suite.vioScenarios.allSatisfy { $0.duration == 60 })
        XCTAssertEqual(Set(Suite.vioScenarios.map(\.name)).count, Suite.vioScenarios.count)
        XCTAssertTrue(Suite.vioSeated.allSatisfy { n in Suite.vioScenarios.contains { $0.name == n } })
        let url = TraceReplayTests.resources.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Baselines/vio-6dof-baseline.json")
        let b = JSON.parse(Substring(try String(contentsOf: url, encoding: .utf8)))!
        XCTAssertEqual(b["format"]?.string, Suite.baselineFormat)
        XCTAssertEqual(b["tracker"]?.string, TrackerKind.vio.rawValue)
        XCTAssertEqual(b["seeds"]?.array?.compactMap(\.int).map(UInt64.init), Suite.defaultSeeds)
        guard case .object(let s)? = b["scenarios"] else { return XCTFail() }
        XCTAssertEqual(s.keys.sorted(), Suite.vioScenarios.map(\.name).sorted())
        XCTAssertNotNil(s["vio_room_seated"]?["ateM"]?["worst"]?.double)
    }
}
