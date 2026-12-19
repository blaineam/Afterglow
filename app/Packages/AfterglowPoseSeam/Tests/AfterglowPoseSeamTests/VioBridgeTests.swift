// The bridge from the app to the core, driven from a simulated trace through the C ABI with no
// camera (plan section 6, tier 0), and the phone trace writer read back by the simulator's reader.
import XCTest
import simd
import AGVio
import VioSim
@testable import AfterglowPoseSeam

final class FramesTests: XCTestCase {
    func testAxisChangesAreProperRotations() {
        for m in [Frames.deviceFromCoreCamera, Frames.appWorldFromCoreWorld] {
            XCTAssertEqual(simd_determinant(m), 1, accuracy: 1e-12)
            let i = m * m.transpose
            XCTAssertEqual(i, matrix_identity_double3x3)
        }
        let t = Frames.reportedImuFromCamera
        let q = simd_quatd(ix: t.q.0, iy: t.q.1, iz: t.q.2, r: t.q.3)
        XCTAssertLessThan(simd_length(q.act(SIMD3(0, 0, 1)) - SIMD3(0, 0, -1)), 1e-12, "the back camera looks out of the back")
        XCTAssertLessThan(simd_length(q.act(SIMD3(1, 0, 0)) - SIMD3(0, -1, 0)), 1e-12, "image right is device -y (landscape right)")
    }

    /// A phone lying screen-up (device z = world up) in the core's world: the back camera looks
    /// straight down in the app's y-up world, and image right is the device's -y.
    func testCameraTransformMeansWhatTheAppExpects() {
        var pose = ag_pose()
        pose.q = (0, 0, 0, 1)
        pose.p = (1, 2, 3)
        let m = Frames.appCameraTransform(pose: pose, imuFromCamera: Frames.reportedImuFromCamera)
        let forward = -SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z)
        XCTAssertLessThan(simd_length(forward - SIMD3(0, -1, 0)), 1e-6)
        let right = SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z)
        // Device -y in the core world is (0, -1, 0); in the app's world (x, z, -y) that is (0, 0, 1).
        XCTAssertLessThan(simd_length(right - SIMD3(0, 0, 1)), 1e-6)
        XCTAssertLessThan(simd_length(SIMD3(m.columns.3.x, m.columns.3.y, m.columns.3.z) - SIMD3(1, 3, -2)), 1e-6, "core z up is app y up")
        // A lever arm moves the camera by the IMU's rotation of it.
        var lever = Frames.reportedImuFromCamera
        lever.p = (0.01, 0, 0)
        let n = Frames.appCameraTransform(pose: pose, imuFromCamera: lever)
        XCTAssertLessThan(simd_length(SIMD3(n.columns.3.x, n.columns.3.y, n.columns.3.z) - SIMD3(1.01, 3, -2)), 1e-6)
    }

    func testReportedCameraFromThePlatform() {
        let k = simd_float3x3(columns: (SIMD3(500, 0, 0), SIMD3(0, 501, 0), SIMD3(320, 240, 1)))
        XCTAssertEqual(ReportedCamera(width: 640, height: 480, intrinsics: k), ReportedCamera(width: 640, height: 480, fx: 500, fy: 501, cx: 320, cy: 240))
        let fov = ReportedCamera(width: 640, height: 480, horizontalFieldOfViewDegrees: 90)
        XCTAssertEqual(fov.fx, 320, accuracy: 1e-9)
        XCTAssertEqual(fov.cy, 240)
    }
}

final class VioBridgeTests: XCTestCase {
    static let seated = Suite.vioScenarios.firstIndex { $0.name == "vio_room_seated" }!

    func sim(seconds: Double) -> SimRun {
        Simulator.run(Suite.config(tracker: .vio, scenario: Self.seated, seed: 3, duration: seconds))
    }

    func drive(_ trace: VioTrace) throws -> [ag_pose] {
        let c = trace.header.camera
        let t = trace.header.imuFromCamera
        var m = ag_transform()
        m.q = (t.q.x, t.q.y, t.q.z, t.q.w)
        m.p = (t.p.x, t.p.y, t.p.z)
        // The header's own camera (with its reported distortion), so the run is the replay's.
        let bridge = try XCTUnwrap(VioBridge(coreCamera: c.abi, imuFromCamera: m))
        var poses: [ag_pose] = []
        for e in trace.events {
            switch e {
            case .imu(let s): XCTAssertEqual(bridge.push(PairedImuSample(tNs: s.t, gyro: s.gyro, accel: s.accel)), Int32(AG_OK))
            case .frame(let f):
                bridge.pushFrame(tNs: f.t, exposureNs: f.exposure, points: f.features.map { TrackedPoint(id: $0.id, u: $0.u, v: $0.v) })
                poses.append(bridge.rawPose(at: f.t))
            case .thermal(_, let level): bridge.setThermal(platformLevel: level)
            case .cost(_, let ns): bridge.reportFrameCost(ns: ns)
            case .groundTruth: break
            }
        }
        return poses
    }

    /// The app's bridge gives exactly the poses the simulator's own replay gives (same core, same
    /// inputs), twice over, and the tracker reaches good health on a seated run.
    func testBridgeMatchesTheReplayBitForBitAndTracks() throws {
        let run = sim(seconds: 30)
        let replay = try XCTUnwrap(Replay.run(run.trace, tracker: .vio))
        let a = try drive(run.trace)
        let b = try drive(run.trace)
        XCTAssertEqual(a.count, replay.poses.count)
        for (i, (x, r)) in zip(a, replay.poses).enumerated() {
            XCTAssertEqual([x.p.0, x.p.1, x.p.2, x.q.0, x.q.1, x.q.2, x.q.3], [r.p.x, r.p.y, r.p.z, r.q.x, r.q.y, r.q.z, r.q.w], "pose \(i)")
            let y = b[i]
            XCTAssertEqual([x.p.0, x.p.1, x.p.2, x.q.0, x.q.1, x.q.2, x.q.3], [y.p.0, y.p.1, y.p.2, y.q.0, y.q.1, y.q.2, y.q.3])
        }
        XCTAssertEqual(a.last.map { [$0.p.0, $0.p.1, $0.p.2] }, replay.poses.last.map { [$0.p.x, $0.p.y, $0.p.z] })
        XCTAssertEqual(a.map(\.health), b.map(\.health))
        XCTAssertGreaterThan(a.filter { $0.health == Int32(AG_HEALTH_GOOD) }.count, a.count / 2, "good for most of the run")
    }

    /// With no feature tracks at all (the phone today: no front-end yet) the core still learns
    /// the rates from the stamps, never claims a good pose, and the app keeps the 3DoF fallback.
    func testWithoutAFrontEndTheCoreLearnsRatesAndNeverClaimsAPose() throws {
        let run = sim(seconds: 6)
        let bridge = try XCTUnwrap(VioBridge(camera: ReportedCamera(width: 640, height: 480, horizontalFieldOfViewDegrees: 110)))
        var last: Int64 = 0
        for e in run.trace.events {
            switch e {
            case .imu(let s): bridge.push(PairedImuSample(tNs: s.t, gyro: s.gyro, accel: s.accel))
            case .frame(let f): bridge.pushFrame(tNs: f.t, exposureNs: f.exposure, points: []); last = f.t
            default: break
            }
        }
        let c = bridge.calibration
        let truth = try XCTUnwrap(run.trace.header.truth)
        XCTAssertEqual(c.imu_rate_hz, truth.imuRateHz, accuracy: truth.imuRateHz * 0.01)
        XCTAssertEqual(c.frame_rate_hz, truth.frameRateHz, accuracy: truth.frameRateHz * 0.01)
        let pose = bridge.pose(at: last)
        XCTAssertNotEqual(pose.health, .good)
        XCTAssertEqual(VioDisplay.choose(health: pose.health), .attitude3DoF)
        XCTAssertEqual(bridge.refusedFrames, 0)
        XCTAssertTrue(bridge.status(at: last).hasPrefix("health "), bridge.status(at: last))
        let luma = [UInt8](repeating: 0, count: 16)
        XCTAssertEqual(luma.withUnsafeBufferPointer { bridge.pushImage(tNs: last + 1, exposureNs: 0, width: 4, height: 4, stride: 4, luma: $0.baseAddress!) },
                       Int32(AG_ERR_ARGUMENT), "too small an image to track")
    }
}

final class VioTraceLinesTests: XCTestCase {
    /// What the phone recorder writes reads back through the simulator's strict reader, every
    /// number bit for bit, with the same events.
    func testPhoneTraceReadsBackThroughTheSimulatorsReader() throws {
        let run = Simulator.run(Suite.config(tracker: .vio, scenario: VioBridgeTests.seated, seed: 5, duration: 2))
        let camera = ReportedCamera(width: 1920, height: 1440, fx: 1012.3456789, fy: 1011.0000001, cx: 959.5, cy: 719.25)
        var text = VioTraceLines.header(device: "iPhone99,9 \"test\"\n", scenario: "phone", camera: camera)
        var expected: [VioTrace.Event] = []
        for e in run.trace.events {
            switch e {
            case .imu(let s):
                text += VioTraceLines.imu(PairedImuSample(tNs: s.t, gyro: s.gyro, accel: s.accel))
                expected.append(e)
            case .frame(let f):
                text += VioTraceLines.frame(tNs: f.t, exposureNs: f.exposure, points: f.features.map { TrackedPoint(id: $0.id, u: $0.u, v: $0.v) })
                expected.append(e)
            default: break
            }
        }
        let end = run.trace.events.compactMap { if case .frame(let f) = $0 { return f.t } else { return nil } }.max()! + 1_000_000
        text += VioTraceLines.thermal(tNs: end, level: 2) + VioTraceLines.cost(tNs: end + 1, ns: 812_345)
        text += VioTraceLines.frame(tNs: end + 2, exposureNs: 0, points: [])
        expected += [.thermal(t: end, level: 2), .cost(t: end + 1, ns: 812_345), .frame(FeatureFrame(t: end + 2, exposure: 0, features: []))]
        let trace = try VioTrace.decode(text)
        XCTAssertEqual(trace.header.device, "iPhone99,9 \"test\"\n")
        XCTAssertFalse(trace.header.synthetic)
        XCTAssertNil(trace.header.truth)
        XCTAssertEqual(trace.header.camera, CameraIntrinsics(model: .radtan, width: 1920, height: 1440, fx: 1012.3456789, fy: 1011.0000001, cx: 959.5, cy: 719.25, dist: []))
        let q = Frames.reportedImuFromCamera.q
        XCTAssertEqual(trace.header.imuFromCamera.q, Quat(x: q.0, y: q.1, z: q.2, w: q.3))
        XCTAssertEqual(trace.events.count, expected.count)
        XCTAssertEqual(trace.events, expected)
        XCTAssertEqual(VioTraceLines.num(-0.0), "-0.0")
        XCTAssertEqual(VioTraceLines.num(.nan), "0")
    }

    func testLumaExportDownscalesByWholeFactors() {
        XCTAssertEqual(LumaExport.factor(width: 640, maxWidth: 640), 1)
        XCTAssertEqual(LumaExport.factor(width: 1920, maxWidth: 640), 3)
        XCTAssertEqual(LumaExport.factor(width: 4032, maxWidth: 640), 7)
        // 5x3 with stride 6, factor 2: two boxes, the odd column and row dropped.
        let src: [UInt8] = [0, 2, 10, 20, 99, 7,
                            4, 6, 30, 41, 99, 7,
                            99, 99, 99, 99, 99, 7]
        let out = src.withUnsafeBufferPointer { LumaExport.downscale($0, width: 5, height: 3, stride: 6, factor: 2) }
        XCTAssertEqual(out.width, 2)
        XCTAssertEqual(out.height, 1)
        XCTAssertEqual(out.pixels, [3, 25], "(0+2+4+6)/4 = 3, (10+20+30+41)/4 = 25.25")
        XCTAssertEqual(LumaExport.pgm(width: 2, height: 1, pixels: [3, 25]), Array("P5\n2 1\n255\n".utf8) + [3, 25])
    }
}
