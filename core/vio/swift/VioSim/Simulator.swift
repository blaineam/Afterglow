// The visual-inertial simulator: a random device looking at a landmark scene along an exact
// trajectory. Output is a trace (what the tracker sees) with exact ground truth beside it.
// SPDX-License-Identifier: AGPL-3.0-or-later
import AGVio
import Foundation

public struct SimConfig: Equatable, Sendable {
    public var scene: SceneKind
    public var motion: MotionKind
    public var duration: Double
    public var seed: UInt64
    public var rollingShutter = false
    public var thermalRamp = false          // the phone heats up: fair at 1/3, serious at 2/3
    public var device: Device? = nil        // nil = drawn from the seed
    public var quietStart = 0.0             // seconds of perfect stillness first (tests of the physics only)
    public var name = ""
    public init(scene: SceneKind, motion: MotionKind, duration: Double, seed: UInt64, rollingShutter: Bool = false,
                thermalRamp: Bool = false, device: Device? = nil, name: String = "") {
        self.scene = scene; self.motion = motion; self.duration = duration; self.seed = seed
        self.rollingShutter = rollingShutter; self.thermalRamp = thermalRamp; self.device = device; self.name = name
    }
}

public struct SimRun: Sendable {
    public var config: SimConfig
    public var device: Device
    public var trajectory: Trajectory
    public var scene: Scene
    public var trace: VioTrace
    /// The landmark behind each feature track: index = track id - 1. Ground truth for tests.
    public var trackLandmarks: [Int]
}

public enum Simulator {
    static func ns(_ seconds: Double) -> Int64 { Int64((seconds * 1e9).rounded()) }

    public static func run(_ config: SimConfig) -> SimRun {
        let device = config.device ?? Device.random(seed: config.seed, rollingShutter: config.rollingShutter)
        var sceneRng = SeededRNG(seed: config.seed, stream: 2)
        var motionRng = SeededRNG(seed: config.seed, stream: 3)
        let scene = Scene.make(config.scene, rng: &sceneRng)
        var traj = Trajectory.make(config.motion, duration: config.duration, rng: &motionRng)
        traj.quietStart = config.quietStart
        let D = config.duration
        let imuFromHead = device.headFromImu.conjugate

        // World-from-IMU at an instant.
        func imuPose(_ k: Kinematics) -> RigidTransform { RigidTransform(q: (k.q * device.headFromImu).normalized, p: k.p) }

        // IMU stream.
        var imuRng = SeededRNG(seed: config.seed, stream: 4)
        var imu: [ImuSample] = []
        let dtImu = 1 / device.imuRateHz
        var bg = device.gyroBias, ba = device.accelBias
        var k = 0
        var lastStamp = Int64.min
        while true {
            let t = Double(k) * dtImu + (k == 0 ? 0 : imuRng.uniform(-1, 1) * device.imuJitterFraction * dtImu)
            if t > D { break }
            k += 1
            let kin = traj.at(t)
            bg += device.gyroBiasWalk * dtImu.squareRoot() * imuRng.gauss3()
            ba += device.accelBiasWalk * dtImu.squareRoot() * imuRng.gauss3()
            let gyro = imuFromHead.rotate(kin.wHead) + bg + device.gyroNoise / dtImu.squareRoot() * imuRng.gauss3()
            let accel = imuFromHead.rotate(kin.fHead) + ba + device.accelNoise / dtImu.squareRoot() * imuRng.gauss3()
            let stamp = device.epochNs + ns(t)
            if stamp <= lastStamp { continue }
            lastStamp = stamp
            imu.append(ImuSample(t: stamp, gyro: gyro, accel: accel))
        }

        // Frames.
        var frameRng = SeededRNG(seed: config.seed, stream: 5)
        var featRng = SeededRNG(seed: config.seed, stream: 6)
        var cam = device.camera.abi
        let W = Double(device.camera.width), H = Double(device.camera.height)
        let period = 1 / device.frameRateHz
        let burstAt = device.dropBurst > 0 ? Int(frameRng.uniform(0.2, 0.8) * D / period) : -1
        var trackOf = [Int64](repeating: -1, count: scene.landmarks.count)
        var nextTrack: Int64 = 1
        var trackLandmarks: [Int] = []
        var frames: [(FeatureFrame, GroundTruthPose)] = []
        var lastFrameStamp = Int64.min
        var n = 0

        func cameraFromWorld(_ t: Double) -> RigidTransform { (imuPose(traj.at(t)) * device.imuFromCamera).inverse }
        // A landmark through the camera, or nil if it is out of range or off the image.
        func observe(_ lm: V3, _ cameraFromWorld: RigidTransform) -> (u: Double, v: Double)? {
            let pc = cameraFromWorld.apply(lm)
            let range = length(pc)
            if range < 0.15 || range > 60 { return nil }
            var pt = [pc.x, pc.y, pc.z], uv = [0.0, 0.0]
            if ag_camera_project(&cam, &pt, &uv) != 1 { return nil }
            if uv[0] < 0 || uv[0] >= W || uv[1] < 0 || uv[1] >= H { return nil }
            return (uv[0], uv[1])
        }

        while true {
            let tCapture = 0.05 + Double(n) * period + frameRng.gauss() * device.frameJitterS
            if tCapture > D { break }
            let index = n
            n += 1
            let dropped = frameRng.chance(device.frameDropProbability) || (burstAt >= 0 && index >= burstAt && index < burstAt + device.dropBurst)
            let tStamp = tCapture + device.tdS
            if dropped || tCapture < 0 || tStamp < 0 || tStamp > D { continue }
            let stamp = device.epochNs + ns(tStamp)
            if stamp <= lastFrameStamp { continue }
            lastFrameStamp = stamp

            let kin = traj.at(tCapture)
            let blurPx = length(kin.wHead) * device.exposureS * device.camera.fx
            let sigma = device.pixelNoise * (1 + blurPx / 8)
            let lossP = min(0.9, device.trackLossProbability + max(0, blurPx - 4) / 60)
            var feats: [Feature] = []
            var active = 0
            // Keep the tracks that survive; the rest are filled from landmarks in view.
            var visible = [(Double, Double)?](repeating: nil, count: scene.landmarks.count)
            let midPose = cameraFromWorld(tCapture)
            for i in scene.landmarks.indices {
                var obs = observe(scene.landmarks[i], midPose)
                if let o = obs, device.rollingShutterS > 0 {
                    // The row a point lands on sets its own capture time: three fixed-point steps
                    // with the exact pose at each (no small-motion approximation).
                    var cur = o
                    for _ in 0..<3 {
                        guard let again = observe(scene.landmarks[i], cameraFromWorld(tCapture + (cur.v / H - 0.5) * device.rollingShutterS)) else { obs = nil; break }
                        cur = again; obs = again
                    }
                }
                visible[i] = obs.map { ($0.u, $0.v) }
                if trackOf[i] >= 0 {
                    if obs == nil || featRng.chance(lossP) { trackOf[i] = -1 } else { active += 1 }
                }
            }
            if active < device.featureCap {
                // New tracks start from a random landmark so the picks do not favour low indices.
                let start = featRng.int(max(1, scene.landmarks.count))
                for j in scene.landmarks.indices {
                    if active >= device.featureCap { break }
                    let i = (start + j) % scene.landmarks.count
                    if trackOf[i] < 0, visible[i] != nil, featRng.chance(0.6) {
                        trackOf[i] = nextTrack; nextTrack += 1; active += 1
                        trackLandmarks.append(i)
                    }
                }
            }
            for i in scene.landmarks.indices where trackOf[i] >= 0 {
                guard let o = visible[i] else { continue }
                var u = o.0 + sigma * featRng.gauss(), v = o.1 + sigma * featRng.gauss()
                if featRng.chance(device.outlierProbability) { u = featRng.uniform(0, W); v = featRng.uniform(0, H) }
                // A front-end reports sub-pixel positions to about 1/64 px.
                u = (u * 64).rounded() / 64; v = (v * 64).rounded() / 64
                if u < 0 || u >= W || v < 0 || v >= H { continue }
                feats.append(Feature(id: trackOf[i], u: u, v: v))
            }
            // Ground truth is the IMU's pose at the stamp on the IMU clock: that is what a pose
            // asked for at this stamp must equal.
            let truth = imuPose(traj.at(tStamp))
            let exposure = ns(device.exposureS * frameRng.uniform(0.8, 1.2))
            frames.append((FeatureFrame(t: stamp, exposure: exposure, features: feats),
                           GroundTruthPose(t: stamp, p: truth.p, q: truth.q)))
        }

        // Merge by stamp; an IMU sample goes before a frame with the same stamp.
        var events: [VioTrace.Event] = []
        events.reserveCapacity(imu.count + 2 * frames.count + 4)
        var thermal: [(Int64, Int)] = config.thermalRamp ? [(device.epochNs + ns(D / 3), 1), (device.epochNs + ns(2 * D / 3), 2)] : []
        var i = 0, f = 0
        while i < imu.count || f < frames.count {
            let ti = i < imu.count ? imu[i].t : Int64.max, tf = f < frames.count ? frames[f].0.t : Int64.max
            let now = min(ti, tf)
            while let first = thermal.first, first.0 <= now { events.append(.thermal(t: first.0, level: first.1)); thermal.removeFirst() }
            if ti <= tf { events.append(.imu(imu[i])); i += 1 } else {
                events.append(.frame(frames[f].0)); events.append(.groundTruth(frames[f].1)); f += 1
            }
        }

        let truth = VioTrace.Truth(tdS: device.tdS, camera: device.camera, imuFromCamera: device.imuFromCamera,
                                   imuRateHz: device.imuRateHz, frameRateHz: device.frameRateHz,
                                   rollingShutterS: device.rollingShutterS)
        let header = VioTrace.Header(device: "VioSim", synthetic: true, scenario: config.name.isEmpty ? "\(config.scene.rawValue)_\(config.motion.rawValue)" : config.name,
                                     seed: config.seed, camera: device.reportedCamera, imuFromCamera: device.reportedImuFromCamera, truth: truth)
        return SimRun(config: config, device: device, trajectory: traj, scene: scene, trace: VioTrace(header: header, events: events), trackLandmarks: trackLandmarks)
    }
}
