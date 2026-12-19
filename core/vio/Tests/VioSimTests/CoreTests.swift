// The C ABI and the portable core, driven from Swift.
import AGVio
import XCTest
@testable import VioSim

final class CoreTests: XCTestCase {
    func makeHandle() -> OpaquePointer {
        var c = ag_default_config()
        return ag_create(&c)!
    }
    @discardableResult func imu(_ h: OpaquePointer, _ t: Int64, _ g: [Double], _ a: [Double]) -> Int32 { ag_push_imu(h, t, g, a) }

    func testAbiVersionAndConfigValidation() {
        XCTAssertEqual(ag_abi_version(), 3)
        var c = ag_default_config()
        let h = ag_create(&c)
        XCTAssertNotNil(h)
        ag_destroy(h)
        XCTAssertNil(ag_create(nil))
        var bad = ag_default_config(); bad.struct_size = 4
        XCTAssertNil(ag_create(&bad))
        bad = ag_default_config(); bad.camera.fx = 0
        XCTAssertNil(ag_create(&bad))
        bad = ag_default_config(); bad.camera.model = 7
        XCTAssertNil(ag_create(&bad))
        bad = ag_default_config(); bad.imu_from_camera.q = (0, 0, 0, 0)
        XCTAssertNil(ag_create(&bad))
        bad = ag_default_config(); bad.camera.dist.2 = .nan
        XCTAssertNil(ag_create(&bad))
        bad = ag_default_config(); bad.max_features = 1; bad.min_features = 5
        XCTAssertNil(ag_create(&bad))
    }

    // MARK: Camera models

    func testFisheyeKnownValues() {
        // Equidistant with no distortion: radius on the image is focal length times the angle.
        let cam = CameraIntrinsics(model: .kannalaBrandt, width: 640, height: 480, fx: 200, fy: 200, cx: 320, cy: 240, dist: [0, 0, 0, 0])
        let p = cam.project(V3(1, 0, 1))!
        XCTAssertEqual(p.u, 320 + 200 * .pi / 4, accuracy: 1e-12)
        XCTAssertEqual(p.v, 240, accuracy: 1e-12)
        // 90 degrees off axis still projects on a fisheye; straight behind does not.
        XCTAssertEqual(cam.project(V3(0, -1, 0))!.v, 240 - 200 * .pi / 2, accuracy: 1e-9)
        XCTAssertNil(cam.project(V3(0, 0, -1)))
        // With k1: theta_d = theta (1 + k1 theta^2).
        let k = CameraIntrinsics(model: .kannalaBrandt, width: 640, height: 480, fx: 200, fy: 200, cx: 320, cy: 240, dist: [0.1, 0, 0, 0])
        let th = Double.pi / 4
        XCTAssertEqual(k.project(V3(0, 1, 1))!.v, 240 + 200 * th * (1 + 0.1 * th * th), accuracy: 1e-12)
    }

    func testRadtanKnownValues() {
        let cam = CameraIntrinsics(model: .radtan, width: 640, height: 480, fx: 300, fy: 310, cx: 320, cy: 240, dist: [-0.1, 0.01, 0.001, -0.002, 0])
        // By hand: x = 0.5, y = -0.25, r2 = 0.3125, radial = 1 - 0.03125 + 0.0009765625.
        let x = 0.5, y = -0.25, r2 = 0.3125
        let radial = 1 - 0.1 * r2 + 0.01 * r2 * r2
        let xd = x * radial + 2 * 0.001 * x * y + -0.002 * (r2 + 2 * x * x)
        let yd = y * radial + 0.001 * (r2 + 2 * y * y) + 2 * -0.002 * x * y
        let p = cam.project(V3(1, -0.5, 2))!
        XCTAssertEqual(p.u, 320 + 300 * xd, accuracy: 1e-12)
        XCTAssertEqual(p.v, 240 + 310 * yd, accuracy: 1e-12)
        XCTAssertNil(cam.project(V3(0, 0, -1)), "a pinhole cannot see behind itself")
        XCTAssertNil(cam.project(V3(1, 0, 0)))
    }

    /// The plan's bound: project(unproject(pixel)) returns the pixel within 1e-6 px, for the
    /// lenses of 60 random devices (both models, 90 to 130 degrees), across the whole image.
    func testProjectUnprojectRoundTripOnRandomDevices() {
        var models = Set<CameraModel>()
        var worst = 0.0
        for seed in 1...60 {
            let d = Device.random(seed: UInt64(seed))
            for cam in [d.camera, d.reportedCamera] {
                models.insert(cam.model)
                for iy in 0...8 { for ix in 0...8 {
                    let u = Double(cam.width) * Double(ix) / 8, v = Double(cam.height) * Double(iy) / 8
                    guard let b = cam.unproject(u: u, v: v) else {
                        // A reported (wrong) distortion may fold before the corner; the true lens never does.
                        XCTAssertNotEqual(cam, d.camera, "seed \(seed): the true lens must cover its own image at \(u),\(v)")
                        continue
                    }
                    XCTAssertEqual(length(b), 1, accuracy: 1e-12)
                    guard let p = cam.project(b * 3.7) else { XCTFail("seed \(seed): unprojected bearing does not project"); continue }
                    worst = max(worst, abs(p.u - u), abs(p.v - v))
                } }
            }
        }
        XCTAssertEqual(models, [.radtan, .kannalaBrandt])
        XCTAssertLessThan(worst, 1e-6)
    }

    // MARK: Online rate estimation

    func testRatesAreLearnedFromTimestampsAlone() {
        // 37 devices, none told its rates: IMU 50 to 800 Hz with jitter, frames 24 to 60 Hz with jitter and drops.
        var worstImu = 0.0, worstFrame = 0.0, worstDrop = 0.0
        for seed in 1...37 {
            var rng = SeededRNG(seed: UInt64(seed), stream: 9)
            let imuHz = rng.logUniform(50, 800), frameHz = rng.uniform(24, 60), drop = rng.uniform(0, 0.15)
            let h = makeHandle(); defer { ag_destroy(h) }
            let epoch: Int64 = 91_000_000_000_000
            var k = 0
            while Double(k) / imuHz < 4 {
                let t = (Double(k) + rng.uniform(-0.05, 0.05)) / imuHz
                imu(h, epoch + Int64(t * 1e9), [0, 0, 0], [0, 0, 9.81]); k += 1
            }
            var n = 0, sent = 0, dropped = 0
            while Double(n) / frameHz < 4 {
                let t = (Double(n) + rng.gauss() * 0.05) / frameHz
                n += 1
                if rng.chance(drop) { dropped += 1; continue }
                XCTAssertEqual(ag_push_features(h, epoch + Int64(t * 1e9), 5_000_000, 0, nil), Int32(AG_OK))
                sent += 1
            }
            var c = ag_calibration()
            XCTAssertEqual(ag_get_calibration(h, &c), Int32(AG_OK))
            worstImu = max(worstImu, abs(c.imu_rate_hz / imuHz - 1))
            worstFrame = max(worstFrame, abs(c.frame_rate_hz / frameHz - 1))
            worstDrop = max(worstDrop, abs(c.frame_drop_fraction - Double(dropped) / Double(sent + dropped)))
            XCTAssertEqual(c.td_valid, 0); XCTAssertEqual(c.camera_valid, 0); XCTAssertEqual(c.extrinsic_valid, 0)
        }
        XCTAssertLessThan(worstImu, 0.005, "IMU rate within 0.5%")
        XCTAssertLessThan(worstFrame, 0.02, "frame rate within 2% despite jitter and up to 15% drops")
        XCTAssertLessThan(worstDrop, 0.04, "drop fraction within 4 points")
    }

    func testRateUnknownUntilEnoughSamples() {
        let h = makeHandle(); defer { ag_destroy(h) }
        var c = ag_calibration()
        ag_get_calibration(h, &c)
        XCTAssertEqual(c.imu_rate_hz, 0); XCTAssertEqual(c.frame_rate_hz, 0)
        for k in 0..<3 { imu(h, Int64(k) * 10_000_000, [0, 0, 0], [0, 0, 9.81]) }
        ag_get_calibration(h, &c)
        XCTAssertEqual(c.imu_rate_hz, 0)
    }

    // MARK: Faults

    func testBadInputIsRefusedAndCountedAndNeverPoisonsThePose() {
        let h = makeHandle(); defer { ag_destroy(h) }
        for k in 0..<200 { XCTAssertEqual(imu(h, Int64(k) * 5_000_000, [0, 0, 0.1], [0, 0, 9.81]), Int32(AG_OK)) }
        XCTAssertEqual(imu(h, 1_000_000_000, [.nan, 0, 0], [0, 0, 9.81]), Int32(AG_ERR_VALUE))
        XCTAssertEqual(imu(h, 1_000_000_000, [0, 0, 0], [0, .infinity, 9.81]), Int32(AG_ERR_VALUE))
        XCTAssertEqual(imu(h, 10_000_000, [0, 0, 0], [0, 0, 9.81]), Int32(AG_ERR_TIME), "time going backwards")
        XCTAssertEqual(imu(h, 995_000_000, [0, 0, 0], [0, 0, 9.81]), Int32(AG_ERR_TIME), "a duplicate stamp")
        XCTAssertEqual(ag_push_features(h, 500_000_000, 0, 0, nil), Int32(AG_OK))
        XCTAssertEqual(ag_push_features(h, 500_000_000, 0, 0, nil), Int32(AG_ERR_TIME))
        XCTAssertEqual(ag_push_features(h, 600_000_000, -1, 0, nil), Int32(AG_ERR_VALUE))
        XCTAssertEqual(ag_push_features(h, 600_000_000, 0, 3, nil), Int32(AG_ERR_ARGUMENT))
        var f = [ag_feature(id: 1, u: .nan, v: 2)]
        XCTAssertEqual(ag_push_features(h, 600_000_000, 0, 1, &f), Int32(AG_ERR_VALUE))
        XCTAssertEqual(ag_push_image(h, 700_000_000, 0, 4, 4, 4, [UInt8](repeating: 0, count: 16)), Int32(AG_ERR_UNSUPPORTED), "the pixel front-end is a later stage and must say so")
        XCTAssertEqual(ag_set_thermal(h, 9), Int32(AG_ERR_ARGUMENT))
        var c = ag_calibration()
        ag_get_calibration(h, &c)
        XCTAssertEqual(c.rejected_samples, 7)
        var p = ag_pose()
        XCTAssertEqual(ag_pose_at(h, 1_000_000_000, &p), Int32(AG_OK))
        for v in [p.p.0, p.p.1, p.p.2, p.q.0, p.q.1, p.q.2, p.q.3, p.v.0, p.v.1, p.v.2] { XCTAssertTrue(v.isFinite) }
        XCTAssertEqual(ag_pose_at(nil, 0, &p), Int32(AG_ERR_ARGUMENT))
    }

    // MARK: Dead reckoning against closed forms

    func testAtRestItFindsGravityAndStaysPut() {
        // The IMU is mounted at an arbitrary tilt; the accelerometer reads the reaction to gravity.
        let tilt = Quat(rotationVector: V3(0.4, -0.7, 1.9))
        let up = tilt.conjugate.rotate(V3(0, 0, 9.80665))
        let t = Tracker(camera: Device.ideal().camera, imuFromCamera: RigidTransform())!
        XCTAssertEqual(t.pose(at: 0).health, .initialising)
        for k in 0..<1000 { t.push(ImuSample(t: Int64(k) * 5_000_000, gyro: .zero, accel: up)) }
        let p = t.pose(at: 999 * 5_000_000)
        XCTAssertEqual(p.health, .degraded, "inertial only is never reported as good")
        XCTAssertLessThan(length(p.p), 1e-9)
        let worldUp = p.q.rotate(up / length(up))
        XCTAssertEqual(worldUp.z, 1, accuracy: 1e-12)
    }

    func testConstantRateTurnMatchesClosedForm() {
        let t = Tracker(camera: Device.ideal().camera, imuFromCamera: RigidTransform())!
        let rate = 1.3   // rad/s about the vertical, starting after the alignment window
        var last: Int64 = 0
        for k in 0..<1200 {
            last = Int64(k) * 2_500_000
            t.push(ImuSample(t: last, gyro: V3(0, 0, k > 200 ? rate : 0), accel: V3(0, 0, 9.80665)))
        }
        // Rate is on from sample 201; midpoint integration sees half of it over the first step.
        let turned = rate * (Double(1199 - 200) - 0.5) * 0.0025
        XCTAssertEqual(t.pose(at: last).q.yaw, atan2(sin(turned), cos(turned)), accuracy: 1e-9)
        XCTAssertLessThan(length(t.pose(at: last).p), 1e-9)
    }

    func testConstantAccelerationMatchesClosedForm() {
        let t = Tracker(camera: Device.ideal().camera, imuFromCamera: RigidTransform())!
        let a = 0.8, dt = 0.0025
        var last: Int64 = 0
        for k in 0..<1000 {
            last = Int64(k) * 2_500_000
            t.push(ImuSample(t: last, gyro: .zero, accel: V3(k > 200 ? a : 0, 0, 9.80665)))
        }
        // Trapezoid over a step input, summed by hand: v = a dt (n - 1/2), p = a dt^2 (n^2 - n + 1/2) / 2.
        let n = Double(999 - 200)
        let v = a * (n - 0.5) * dt
        let p = t.pose(at: last)
        XCTAssertEqual(p.v.x, v, accuracy: 1e-9)
        XCTAssertEqual(p.p.x, 0.5 * a * dt * dt * (n * n - n + 0.5), accuracy: 1e-9)
        XCTAssertEqual(p.p.z, 0, accuracy: 1e-9)
        // Asking between and beyond samples: interpolation inside, bounded extrapolation outside.
        let mid = t.pose(at: last - 1_250_000)
        XCTAssertLessThan(mid.p.x, p.p.x); XCTAssertGreaterThan(mid.p.x, t.pose(at: last - 2_500_000).p.x)
        let ahead = t.pose(at: last + 50_000_000)
        XCTAssertEqual(ahead.p.x, p.p.x + v * 0.05, accuracy: 1e-9)
        let far = t.pose(at: last + 5_000_000_000)
        XCTAssertEqual(far.p.x, p.p.x + v * 0.1, accuracy: 1e-9, "extrapolation stops at 0.1 s")
    }

    func testResetForgetsStateButKeepsWorking() {
        let t = Tracker(camera: Device.ideal().camera, imuFromCamera: RigidTransform())!
        for k in 0..<400 { t.push(ImuSample(t: Int64(k) * 5_000_000, gyro: .zero, accel: V3(1, 0, 9.8))) }
        t.reset()
        XCTAssertEqual(t.pose(at: 0).health, .initialising)
        XCTAssertEqual(t.calibration.imuRateHz, 0)
        // After a reset the clock may restart (a new session).
        for k in 0..<400 { XCTAssertEqual(t.push(ImuSample(t: Int64(k) * 5_000_000, gyro: .zero, accel: V3(0, 0, 9.8))), Int32(AG_OK)) }
        XCTAssertEqual(t.pose(at: 399 * 5_000_000).health, .degraded)
    }

    // MARK: Adaptive budget

    func testBudgetFollowsTheDeviceNotATable() {
        func settle(frameHz: Double, costS: Double, thermal: Int32) -> (features: Int32, divisor: Int32) {
            let h = makeHandle(); defer { ag_destroy(h) }
            ag_set_thermal(h, thermal)
            for k in 0..<400 {
                ag_push_features(h, Int64(Double(k) / frameHz * 1e9) + 1, 0, 0, nil)
                ag_report_frame_cost(h, Int64(costS * 1e9))
            }
            var c = ag_calibration(); ag_get_calibration(h, &c)
            XCTAssertEqual(c.thermal, thermal)
            return (c.feature_budget, c.update_divisor)
        }
        // A cheap frame on any device: full features, every frame.
        for hz in [24.0, 30, 60] {
            let b = settle(frameHz: hz, costS: 0.0005, thermal: 0)
            XCTAssertEqual(b.features, 300); XCTAssertEqual(b.divisor, 1)
        }
        // The same 9 ms cost: fine at 24 Hz (35% of 41.7 ms = 14.6 ms), too much at 60 Hz (5.8 ms).
        let slow = settle(frameHz: 24, costS: 0.009, thermal: 0), fast = settle(frameHz: 60, costS: 0.009, thermal: 0)
        XCTAssertEqual(slow.divisor, 1)
        XCTAssertEqual(fast.features, 40, "features go to the minimum first")
        XCTAssertGreaterThan(fast.divisor, 1, "then the update rate drops")
        // Heat shrinks the share: a cost that fits when cool does not when the phone is hot.
        let cool = settle(frameHz: 30, costS: 0.008, thermal: 0), hot = settle(frameHz: 30, costS: 0.008, thermal: 3)
        XCTAssertEqual(cool.divisor, 1)
        XCTAssertGreaterThan(hot.divisor, cool.divisor)
        XCTAssertLessThanOrEqual(hot.features, cool.features)
        // A cost nothing can fit stops at the floor instead of running away.
        let hopeless = settle(frameHz: 60, costS: 1.0, thermal: 3)
        XCTAssertEqual(hopeless.features, 40); XCTAssertEqual(hopeless.divisor, 4)
    }

    func testBudgetRecoversWhenTheLoadGoes() {
        let h = makeHandle(); defer { ag_destroy(h) }
        var c = ag_calibration()
        for k in 0..<300 { ag_push_features(h, Int64(k) * 33_333_333 + 1, 0, 0, nil); ag_report_frame_cost(h, 40_000_000) }
        ag_get_calibration(h, &c)
        XCTAssertEqual(c.feature_budget, 40); XCTAssertGreaterThan(c.update_divisor, 1)
        for k in 300..<900 { ag_push_features(h, Int64(k) * 33_333_333 + 1, 0, 0, nil); ag_report_frame_cost(h, 300_000) }
        ag_get_calibration(h, &c)
        XCTAssertEqual(c.feature_budget, 300); XCTAssertEqual(c.update_divisor, 1)
    }

    func makeRotationHandle() -> OpaquePointer {
        var c = ag_default_config()
        c.tracker = Int32(AG_TRACKER_ROTATION)
        return ag_create(&c)!
    }

    /// Frames the budget skips cost almost nothing; they must not count as cheap frames. A real
    /// update at 1.1 times the one-frame target settles at every other frame and stays there.
    func testSkippedFramesDoNotMakeTheBudgetFlap() {
        let h = makeRotationHandle(); defer { ag_destroy(h) }
        let period = 1.0 / 60, real = 1.1 * 0.35 * period
        var c = ag_calibration(), changes = 0, last: Int32 = 0
        for k in 0..<900 {
            ag_get_calibration(h, &c)
            let runs = k % Int(c.update_divisor) == 0   // what the core will do with this frame
            ag_push_features(h, Int64(Double(k) * period * 1e9) + 1, 0, 0, nil)
            ag_report_frame_cost(h, Int64((runs ? real : 0.0001) * 1e9))
            ag_get_calibration(h, &c)
            if k >= 600 && c.update_divisor != last { changes += 1 }
            last = c.update_divisor
        }
        XCTAssertEqual(c.feature_budget, 40)
        XCTAssertEqual(c.update_divisor, 2)
        XCTAssertEqual(changes, 0, "the divisor holds still")
    }

    /// A device that falls behind delivers every other frame: the interval it delivers doubles,
    /// but the time one frame may take must not, or the budget grows into the overload.
    func testFallingBehindDoesNotGrowTheBudget() {
        let h = makeRotationHandle(); defer { ag_destroy(h) }
        var c = ag_calibration(), t = 1.0
        for _ in 0..<300 { t += 1.0 / 60; ag_push_features(h, Int64(t * 1e9), 0, 0, nil); ag_report_frame_cost(h, 2_000_000) }
        ag_get_calibration(h, &c)
        XCTAssertEqual(c.feature_budget, 300, "cheap frames: everything")
        // Now 6.5 ms a frame (over 35% of 16.7 ms, under 60% of 35% of 33 ms) and only every
        // other frame arrives: judged by the delivered interval, the budget would grow again.
        for _ in 0..<300 { t += 2.0 / 60; ag_push_features(h, Int64(t * 1e9), 0, 0, nil); ag_report_frame_cost(h, 6_500_000) }
        ag_get_calibration(h, &c)
        XCTAssertEqual(c.frame_rate_hz, 30, accuracy: 0.5, "the delivered rate")
        XCTAssertEqual(c.feature_budget, 40, "the budget shrank instead of taking the doubled interval")
    }

    // MARK: Portability

    /// The core must build anywhere: only the C and C++ standard library, no platform headers.
    func testCoreIncludesNoPlatformHeaders() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let allowed: Set<String> = ["<stdint.h>", "<cmath>", "<algorithm>", "<array>", "<cstdint>", "<new>",
                                    "\"ag_vio.h\"", "\"math.hpp\"", "\"budget.hpp\"", "\"dead_reckoning.hpp\"", "\"rate_estimator.hpp\"", "\"relative_rotation.hpp\"", "\"rotation_filter.hpp\"", "\"small_linalg.hpp\"", "\"vio_filter.hpp\""]
        var seen = 0
        for dir in ["include", "src"] {
            for name in try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(dir).path).sorted() {
                let text = try String(contentsOf: root.appendingPathComponent(dir).appendingPathComponent(name), encoding: .utf8)
                seen += 1
                for word in ["__APPLE__", "__ANDROID__", "TargetConditionals", "CoreFoundation", "dispatch", "pthread", "std::thread", "chrono", "getenv", "fopen", "iostream", "throw ", "static thread_local"] {
                    XCTAssertFalse(text.contains(word), "\(dir)/\(name) mentions \(word)")
                }
                for line in text.split(separator: "\n") where line.hasPrefix("#include") {
                    let inc = line.dropFirst("#include".count).trimmingCharacters(in: .whitespaces)
                    XCTAssertTrue(allowed.contains(inc), "\(dir)/\(name) includes \(inc)")
                }
            }
        }
        XCTAssertGreaterThanOrEqual(seen, 7)
    }
}
