// The simulator: exact kinematics, randomised devices, geometry and timing conventions.
import XCTest
@testable import VioSim

final class SimTests: XCTestCase {
    /// Velocity, acceleration and body rate come from jets; here they are checked against
    /// central differences of the pose, for every kind of motion.
    func testKinematicsAreTheDerivativesOfThePose() {
        for kind in MotionKind.allCases {
            var rng = SeededRNG(seed: 11, stream: 3)
            let tr = Trajectory.make(kind, duration: 12, rng: &rng)
            let h = 1e-5
            var peakRate = 0.0
            for i in 0..<240 {
                let t = 0.05 + Double(i) * 0.0497
                let k = tr.at(t), a = tr.at(t - h), b = tr.at(t + h)
                let v = (b.p - a.p) / (2 * h), acc = (b.v - a.v) / (2 * h)
                XCTAssertLessThan(length(k.v - v), 1e-6, "\(kind) velocity at \(t)")
                XCTAssertLessThan(length(k.a - acc), 1e-5, "\(kind) acceleration at \(t)")
                // Body rate: q(t-h)^-1 q(t+h) is a rotation by w * 2h.
                let dq = (a.q.conjugate * b.q).normalized
                let w = V3(dq.x, dq.y, dq.z) * (2 / (2 * h)) * (dq.w < 0 ? -1 : 1)
                XCTAssertLessThan(length(k.wHead - w), 1e-5, "\(kind) body rate at \(t)")
                peakRate = max(peakRate, length(k.wHead))
            }
            if kind == .fastTurns { XCTAssertGreaterThan(peakRate, 150 * .pi / 180, "fast turns reach at least 150 deg/s") }
            if kind == .still { XCTAssertLessThan(peakRate, 3 * .pi / 180) }
            // Every motion starts from rest, so a tracker's gravity alignment has a fair start.
            let k0 = tr.at(0)
            XCTAssertLessThan(length(k0.v), 1e-12); XCTAssertLessThan(length(k0.a), 1e-12); XCTAssertLessThan(length(k0.wHead), 1e-12)
        }
    }

    func testSameSeedSameRunDifferentSeedDifferentDevice() {
        let c = SimConfig(scene: .room, motion: .mixed, duration: 3, seed: 42)
        let a = Simulator.run(c), b = Simulator.run(c)
        XCTAssertEqual(a.trace, b.trace)
        XCTAssertEqual(a.trace.encoded(), b.trace.encoded())
        var other = c; other.seed = 43
        let d = Simulator.run(other)
        XCTAssertNotEqual(a.device, d.device)
        XCTAssertNotEqual(a.trace, d.trace)
    }

    /// The owner requirement in one test: the devices cover the stated ranges, and nothing a
    /// tracker could key on is constant across them.
    func testDevicesAreRandomisedAcrossTheWholeRange() {
        let devices = (1...300).map { Device.random(seed: UInt64($0)) }
        func range(_ f: (Device) -> Double) -> (Double, Double) { let v = devices.map(f); return (v.min()!, v.max()!) }
        let fr = range(\.frameRateHz), ir = range(\.imuRateHz), td = range(\.tdS), fov = range(\.hfovDeg)
        XCTAssertGreaterThanOrEqual(fr.0, 24); XCTAssertLessThanOrEqual(fr.1, 60); XCTAssertLessThan(fr.0, 26); XCTAssertGreaterThan(fr.1, 58)
        XCTAssertGreaterThanOrEqual(ir.0, 50); XCTAssertLessThanOrEqual(ir.1, 800); XCTAssertLessThan(ir.0, 60); XCTAssertGreaterThan(ir.1, 700)
        XCTAssertGreaterThanOrEqual(td.0, -0.040); XCTAssertLessThanOrEqual(td.1, 0.040); XCTAssertLessThan(td.0, -0.035); XCTAssertGreaterThan(td.1, 0.035)
        XCTAssertGreaterThanOrEqual(fov.0, 90); XCTAssertLessThanOrEqual(fov.1, 130); XCTAssertLessThan(fov.0, 93); XCTAssertGreaterThan(fov.1, 127)
        XCTAssertEqual(Set(devices.map(\.camera.model)), [.radtan, .kannalaBrandt])
        XCTAssertGreaterThan(Set(devices.map { "\($0.camera.width)x\($0.camera.height)" }).count, 3)
        XCTAssertGreaterThan(Set(devices.map { $0.headFromImu.array.map { ($0 * 100).rounded() } }).count, 12, "IMU axis conventions vary")
        XCTAssertTrue(devices.contains { $0.frameDropProbability > 0.03 }); XCTAssertTrue(devices.contains { $0.frameDropProbability == 0 })
        XCTAssertTrue(devices.contains { $0.dropBurst > 0 })
        for d in devices {
            // What the platform reports is never the truth: the tracker has to refine it.
            XCTAssertNotEqual(d.reportedCamera, d.camera)
            XCTAssertGreaterThan(abs(d.reportedCamera.fx / d.camera.fx - 1) + abs(d.reportedCamera.cx - d.camera.cx), 1e-6)
            XCTAssertEqual(d.reportedImuFromCamera.p, .zero)
            let off = (d.reportedImuFromCamera.q.conjugate * d.imuFromCamera.q).normalized.angle * 180 / .pi
            XCTAssertLessThan(off, 3.6); XCTAssertLessThan(length(d.imuFromCamera.p), 0.09)
            XCTAssertGreaterThan(d.epochNs, 1_000_000_000_000, "the clock never starts near zero")
        }
        XCTAssertTrue(Device.random(seed: 5, rollingShutter: true).rollingShutterS >= 0.005)
    }

    /// The header gives the tracker no rate and no time offset (only `truth`, which replay never passes on).
    func testHeaderCarriesNoRatesOrTimeOffsetOutsideTruth() throws {
        var t = Simulator.run(SimConfig(scene: .lowTexture, motion: .still, duration: 1, seed: 7)).trace
        XCTAssertNotNil(t.header.truth)
        t.header.truth = nil
        let head = String(t.encoded().split(separator: "\n")[0])
        for word in ["Hz", "td", "rate", "fps", "rolling", "offset"] { XCTAssertFalse(head.contains(word), "header mentions \(word): \(head)") }
        XCTAssertEqual(try VioTrace.decode(t.encoded()).header.truth, nil)
    }

    /// Geometry and the time-offset convention, checked on the raw observations: a feature is
    /// its landmark projected through the TRUE lens and mounting from the pose at (stamp - td).
    func testObservationsAreTheLandmarksSeenAtStampMinusTd() {
        var d = Device.ideal(frameRateHz: 30, imuRateHz: 200)
        d.tdS = 0.031
        d.epochNs = 5_000_000_000_000
        let sim = Simulator.run(SimConfig(scene: .room, motion: .seatedLook, duration: 3, seed: 3, device: d))
        var checked = 0, worstRight = 0.0, worstIfTdIgnored = 0.0
        for e in sim.trace.events {
            guard case .frame(let f) = e else { continue }
            let stamp = Double(f.t - d.epochNs) * 1e-9
            for (tOffset, isTruth) in [(d.tdS, true), (0.0, false)] {
                let k = sim.trajectory.at(stamp - tOffset)
                let worldFromCamera = RigidTransform(q: (k.q * d.headFromImu).normalized, p: k.p) * d.imuFromCamera
                for x in f.features {
                    let lm = sim.scene.landmarks[sim.trackLandmarks[Int(x.id) - 1]]
                    guard let p = d.camera.project(worldFromCamera.inverse.apply(lm)) else { if isTruth { XCTFail("a tracked landmark does not project") }; continue }
                    let err = max(abs(p.u - x.u), abs(p.v - x.v))
                    if isTruth { worstRight = max(worstRight, err); checked += 1 } else { worstIfTdIgnored = max(worstIfTdIgnored, err) }
                }
            }
            XCTAssertLessThanOrEqual(f.features.count, d.featureCap)
        }
        XCTAssertGreaterThan(checked, 3000)
        XCTAssertLessThan(worstRight, 1.0 / 64, "exact up to the 1/64 px rounding (plus 1 ns stamp rounding)")
        XCTAssertGreaterThan(worstIfTdIgnored, 2, "ignoring a 31 ms offset must visibly misplace features")
    }

    func testGroundTruthIsTheImuPoseAtTheStamp() {
        let sim = Simulator.run(SimConfig(scene: .near, motion: .walk, duration: 3, seed: 9))
        let d = sim.device
        var n = 0
        for g in sim.trace.groundTruth {
            let k = sim.trajectory.at(Double(g.t - d.epochNs) * 1e-9)
            XCTAssertLessThan(length(g.p - k.p), 1e-8)
            XCTAssertLessThan((g.q.conjugate * (k.q * d.headFromImu)).normalized.angle, 1e-7)
            n += 1
        }
        XCTAssertGreaterThan(n, 50)
    }

    func testImuStreamIsTheKinematicsPlusBiasAndNoise() {
        // Ideal device: the samples are exactly the body rate and specific force in the IMU's axes.
        var d = Device.ideal(imuRateHz: 317)
        d.epochNs = 77_000_000_000_000
        let sim = Simulator.run(SimConfig(scene: .lowTexture, motion: .fastTurns, duration: 4, seed: 2, device: d))
        var count = 0
        for e in sim.trace.events {
            guard case .imu(let s) = e else { continue }
            let k = sim.trajectory.at(Double(s.t - d.epochNs) * 1e-9)
            XCTAssertLessThan(length(d.headFromImu.rotate(s.gyro) - k.wHead), 1e-6)
            XCTAssertLessThan(length(d.headFromImu.rotate(s.accel) - k.fHead), 1e-5)
            count += 1
        }
        XCTAssertEqual(Double(count), 4 * 317, accuracy: 3)
        // At rest the accelerometer reads +g along world up.
        let first = sim.trajectory.at(0)
        XCTAssertEqual(first.q.rotate(first.fHead).z, 9.80665, accuracy: 1e-9)
        // A real device: the mean gyro error over a still run is its bias.
        let real = Simulator.run(SimConfig(scene: .lowTexture, motion: .still, duration: 20, seed: 4))
        var sum = V3.zero, m = 0.0
        for e in real.trace.events { if case .imu(let s) = e { sum += s.gyro; m += 1 } }
        XCTAssertLessThan(length(sum / m - real.device.gyroBias), 2e-3)
        XCTAssertGreaterThan(length(real.device.gyroBias), 1e-4)
    }

    func testFrameTimingJitterDropsAndRollingShutter() {
        var d = Device.random(seed: 12)
        d.frameRateHz = 30; d.frameDropProbability = 0.1; d.dropBurst = 6; d.frameJitterS = 0.002
        let sim = Simulator.run(SimConfig(scene: .room, motion: .seatedLook, duration: 20, seed: 12, device: d))
        let stamps: [Int64] = sim.trace.events.compactMap { if case .frame(let f) = $0 { return f.t } else { return nil } }
        let gaps = zip(stamps.dropFirst(), stamps).map { Double($0 - $1) * 1e-9 }
        XCTAssertTrue(gaps.allSatisfy { $0 > 0 })
        XCTAssertLessThan(Double(stamps.count), 600 * 0.95); XCTAssertGreaterThan(Double(stamps.count), 600 * 0.8)
        XCTAssertGreaterThan(gaps.max()!, 6.5 / 30, "the burst leaves a gap of at least 7 frame intervals")
        XCTAssertGreaterThan(Set(gaps.map { ($0 * 1e4).rounded() }).count, 20, "intervals jitter")
        // Rolling shutter moves features (it is not a no-op) and the run stays valid.
        var g = Device.ideal(); g.rollingShutterS = 0
        var r = g; r.rollingShutterS = 0.03
        let cfg = SimConfig(scene: .room, motion: .fastTurns, duration: 3, seed: 5)
        var cg = cfg; cg.device = g
        var cr = cfg; cr.device = r
        let fg = Simulator.run(cg).trace, fr = Simulator.run(cr).trace
        XCTAssertNotEqual(fg, fr)
        XCTAssertEqual(fg.groundTruth, fr.groundTruth, "the shutter changes what is seen, not where the head was")
    }

    func testScenesAreWhatTheyClaim() {
        func ranges(_ kind: SceneKind) -> [Double] {
            var rng = SeededRNG(seed: 21, stream: 2)
            return Scene.make(kind, rng: &rng).landmarks.map { length($0) }.sorted()
        }
        let room = ranges(.room), low = ranges(.lowTexture), near = ranges(.near), far = ranges(.far)
        XCTAssertGreaterThan(room.count, 500)
        XCTAssertLessThan(low.count, 40, "low texture means few landmarks")
        XCTAssertLessThan(near[near.count / 2], 1.0, "most of a near scene is within arm's reach")
        XCTAssertGreaterThan(far[far.count / 10], 3.0); XCTAssertGreaterThan(far[far.count / 2], 8.0)
        XCTAssertLessThan(room.last!, 8)
        // Low texture gives the tracker few features per frame; a room fills its cap.
        func meanFeatures(_ kind: SceneKind) -> Double {
            let t = Simulator.run(SimConfig(scene: kind, motion: .seatedLook, duration: 4, seed: 6)).trace
            let c: [Int] = t.events.compactMap { if case .frame(let f) = $0 { return f.features.count } else { return nil } }
            return Double(c.reduce(0, +)) / Double(c.count)
        }
        XCTAssertLessThan(meanFeatures(.lowTexture), 30)
        XCTAssertGreaterThan(meanFeatures(.room), 60)
    }

    func testThermalRampIsInTheTraceAndReachesTheTracker() {
        let sim = Simulator.run(SimConfig(scene: .room, motion: .still, duration: 3, seed: 8, thermalRamp: true))
        let levels: [Int] = sim.trace.events.compactMap { if case .thermal(_, let l) = $0 { return l } else { return nil } }
        XCTAssertEqual(levels, [1, 2])
        XCTAssertEqual(Replay.run(sim.trace)!.calibration.thermal, 2)
    }
}
