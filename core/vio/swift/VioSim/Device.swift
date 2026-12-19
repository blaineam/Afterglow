// A device drawn at random from a seed. Nothing in the tracker may be tuned to one phone, so no
// two simulator runs share a device: rates, timing, optics, mounting and sensor quality all move.
// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

public struct Device: Equatable, Sendable {
    // Camera timing
    public var frameRateHz: Double          // 24 to 60
    public var frameJitterS: Double         // standard deviation of the frame interval
    public var frameDropProbability: Double
    public var dropBurst: Int               // one run of consecutive drops somewhere in the session (0 = none)
    public var tdS: Double                  // stamp = capture time + td; -40 to +40 ms
    public var exposureS: Double
    public var rollingShutterS: Double      // readout time top row to bottom row; 0 = global shutter
    // IMU
    public var imuRateHz: Double            // 50 to 800
    public var imuJitterFraction: Double    // of one IMU interval
    public var gyroNoise: Double            // rad/s/sqrt(Hz)
    public var accelNoise: Double           // m/s^2/sqrt(Hz)
    public var gyroBiasWalk: Double         // rad/s^2/sqrt(Hz)
    public var accelBiasWalk: Double        // m/s^3/sqrt(Hz)
    public var gyroBias: V3
    public var accelBias: V3
    // Optics: what the lens really is, and what the platform reports (the tracker's starting guess)
    public var hfovDeg: Double              // 90 to 130
    public var camera: CameraIntrinsics
    public var reportedCamera: CameraIntrinsics
    // Mounting
    public var headFromImu: Quat            // the IMU's axis convention: one of the 24 axis-aligned rotations
    public var imuFromCamera: RigidTransform
    public var reportedImuFromCamera: RigidTransform
    // Front-end behaviour
    public var pixelNoise: Double           // px, one sigma
    public var outlierProbability: Double
    public var trackLossProbability: Double // per feature per frame
    public var featureCap: Int
    public var epochNs: Int64               // the IMU clock does not start at zero

    /// Camera frame (x right, y down, z forward) in the head frame (x forward, y left, z up).
    static let headFromCameraNominal: Quat = {
        // columns: cam x -> -y, cam y -> -z, cam z -> +x
        (Quat(axis: V3(0, 0, 1), angle: -.pi / 2) * Quat(axis: V3(1, 0, 0), angle: -.pi / 2)).normalized
    }()

    public static func random(seed: UInt64, rollingShutter: Bool = false) -> Device {
        var r = SeededRNG(seed: seed, stream: 1)
        let frameRate = r.uniform(24, 60)
        let imuRate = r.logUniform(50, 800)
        let sizes = [(640, 480), (640, 360), (960, 540), (480, 360), (800, 600)]
        let (w, h) = sizes[r.int(sizes.count)]
        let hfov = r.uniform(90, 130)
        let half = hfov / 2 * .pi / 180
        var cam: CameraIntrinsics
        if hfov <= 100 && r.chance(0.5) {
            let k1 = r.uniform(-0.08, 0.02), k2 = r.uniform(-0.004, 0.01)
            let x = tan(half), xd = x * (1 + k1 * x * x + k2 * x * x * x * x)
            cam = CameraIntrinsics(model: .radtan, width: w, height: h, fx: Double(w) / 2 / xd, fy: 0, cx: 0, cy: 0,
                                   dist: [k1, k2, r.uniform(-0.001, 0.001), r.uniform(-0.001, 0.001), 0])
        } else {
            let k = [r.uniform(-0.05, 0.05), r.uniform(-0.01, 0.01), r.uniform(-0.002, 0.002), r.uniform(-0.0005, 0.0005)]
            let t2 = half * half
            let thd = half * (1 + t2 * (k[0] + t2 * (k[1] + t2 * (k[2] + t2 * k[3]))))
            cam = CameraIntrinsics(model: .kannalaBrandt, width: w, height: h, fx: Double(w) / 2 / thd, fy: 0, cx: 0, cy: 0, dist: k)
        }
        cam.fy = cam.fx * r.uniform(0.995, 1.005)
        cam.cx = Double(w) / 2 + r.uniform(-0.02, 0.02) * Double(w)
        cam.cy = Double(h) / 2 + r.uniform(-0.02, 0.02) * Double(w)
        // The platform's report: focal a few percent off, centre off, distortion missing or wrong.
        var rep = cam
        let fe = r.uniform(0.96, 1.04)
        rep.fx = cam.fx * fe; rep.fy = cam.fx * fe
        rep.cx = cam.cx + r.uniform(-0.015, 0.015) * Double(w)
        rep.cy = cam.cy + r.uniform(-0.015, 0.015) * Double(w)
        rep.dist = r.chance(0.5) ? cam.dist.map { _ in 0 } : cam.dist.map { $0 * (1 + 0.3 * r.gauss()) }

        // IMU axes: any axis-aligned convention.
        let headFromImu = (Quat(axis: V3(0, 0, 1), angle: Double(r.int(4)) * .pi / 2)
            * Quat(axis: V3(0, 1, 0), angle: Double(r.int(4)) * .pi / 2)
            * Quat(axis: V3(1, 0, 0), angle: Double(r.int(4)) * .pi / 2)).normalized
        let nominal = (headFromImu.conjugate * headFromCameraNominal).normalized
        // True mounting: up to about 2 degrees and a few centimetres from what is reported.
        let misalign = Quat(rotationVector: r.uniform3(2 * .pi / 180))
        let trueExtr = RigidTransform(q: (nominal * misalign).normalized, p: r.uniform3(0.05))
        let reported = RigidTransform(q: nominal, p: .zero)

        return Device(
            frameRateHz: frameRate,
            frameJitterS: r.uniform(0, 0.08) / frameRate,
            frameDropProbability: r.chance(0.3) ? 0 : r.uniform(0, 0.06),
            dropBurst: r.chance(0.3) ? 3 + r.int(8) : 0,
            tdS: r.uniform(-0.040, 0.040),
            exposureS: r.uniform(0.001, 0.012),
            rollingShutterS: rollingShutter ? r.uniform(0.005, 0.030) : 0,
            imuRateHz: imuRate,
            imuJitterFraction: r.uniform(0, 0.05),
            gyroNoise: r.logUniform(1e-4, 5e-4),
            accelNoise: r.logUniform(1e-3, 5e-3),
            gyroBiasWalk: r.logUniform(1e-6, 2e-5),
            accelBiasWalk: r.logUniform(2e-5, 5e-4),
            gyroBias: r.uniform3(0.01),
            accelBias: r.uniform3(0.08),
            hfovDeg: hfov,
            camera: cam,
            reportedCamera: rep,
            headFromImu: headFromImu,
            imuFromCamera: trueExtr,
            reportedImuFromCamera: reported,
            pixelNoise: r.uniform(0.2, 1.0),
            outlierProbability: r.uniform(0, 0.04),
            trackLossProbability: r.uniform(0.005, 0.04),
            featureCap: 80 + r.int(141),
            epochNs: Int64(r.uniform(1e12, 4e14))
        )
    }

    /// An ideal device: every error off. For tests that check the physics, not robustness.
    public static func ideal(frameRateHz: Double = 30, imuRateHz: Double = 400) -> Device {
        var d = Device.random(seed: 0)
        d.frameRateHz = frameRateHz; d.frameJitterS = 0; d.frameDropProbability = 0; d.dropBurst = 0; d.tdS = 0
        d.rollingShutterS = 0; d.imuRateHz = imuRateHz; d.imuJitterFraction = 0
        d.gyroNoise = 0; d.accelNoise = 0; d.gyroBiasWalk = 0; d.accelBiasWalk = 0; d.gyroBias = .zero; d.accelBias = .zero
        d.reportedCamera = d.camera
        d.reportedImuFromCamera = d.imuFromCamera
        d.pixelNoise = 0; d.outlierProbability = 0; d.trackLossProbability = 0; d.epochNs = 0
        return d
    }
}
