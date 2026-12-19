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
    public var hands = false                // two hands move in front of the camera: features that are not the world
    public var device: Device? = nil        // nil = drawn from the seed
    public var quietStart = 0.0             // seconds of perfect stillness first (tests of the physics only)
    /// A dim room (image suite): the exposure is long, half to all of the frame interval, so
    /// motion blur is as long as a phone's indoor video, and the sensor gain (noise) is higher.
    /// Drawn from its own stream: every other run is unchanged by it.
    public var dim = false
    /// The phone's input path (image suite): the camera reports its intrinsics at a 1920-wide
    /// full plane and the image is that plane with a padded row stride, as the app hands it.
    public var phonePlane = false
    /// The image runs report a modelled frame cost to the core after every image (image suite),
    /// so the budget's ladder (features, image reduction, update divisor) runs in the scored
    /// runs. A deterministic model of pixels and features (Suite.modelledCostNs), not a
    /// measurement of any device.
    public var modelledCost = false
    public var name = ""
    public init(scene: SceneKind, motion: MotionKind, duration: Double, seed: UInt64, rollingShutter: Bool = false,
                thermalRamp: Bool = false, hands: Bool = false, device: Device? = nil, name: String = "") {
        self.scene = scene; self.motion = motion; self.duration = duration; self.seed = seed
        self.rollingShutter = rollingShutter; self.thermalRamp = thermalRamp; self.hands = hands; self.device = device; self.name = name
    }
}

public struct SimRun: Sendable {
    public var config: SimConfig
    public var device: Device
    public var trajectory: Trajectory
    public var scene: Scene
    public var trace: VioTrace
    /// The landmark behind each feature track: index = track id - 1. Ground truth for tests.
    /// An index at or past `scene.landmarks.count` is a point on a hand, not the world.
    public var trackLandmarks: [Int]
    /// Capture time (simulation seconds, the middle of the exposure and of the readout) of each
    /// frame of the trace, in order. For the image renderer; not part of the trace.
    public var frameCaptureS: [Double] = []
    /// The hands (when the scenario has them), for the image renderer.
    var handModels: [Hand] = []
}

/// A hand: a blob of trackable points carried with the head and moving on its own in front of it.
struct Hand {
    var base: V3                    // centre in the head frame (x forward, y left, z up)
    var x = Channel(), y = Channel(), z = Channel()
    var points: [V3]                // offsets from the centre
    func centre(_ t: Double) -> V3 {
        let j = Jet.time(t)
        return base + V3(x.eval(j).v, y.eval(j).v, z.eval(j).v)
    }
    static func make(side: Double, rng: inout SeededRNG) -> Hand {
        var h = Hand(base: V3(rng.uniform(0.30, 0.50), side * rng.uniform(0.06, 0.20), rng.uniform(-0.28, -0.05)), points: [])
        func wave(_ rng: inout SeededRNG) -> [Wave] {
            (0..<2).map { _ in Wave(amp: rng.uniform(0.015, 0.06), freqHz: rng.uniform(0.2, 1.2), phase: rng.uniform(0, 2 * .pi)) }
        }
        h.x.waves = wave(&rng); h.y.waves = wave(&rng); h.z.waves = wave(&rng)
        for _ in 0..<(12 + rng.int(19)) { h.points.append(rng.uniform3(0.06)) }
        return h
    }
}

public enum Simulator {
    static func ns(_ seconds: Double) -> Int64 { Int64((seconds * 1e9).rounded()) }

    public static func run(_ config: SimConfig) -> SimRun {
        var device = config.device ?? Device.random(seed: config.seed, rollingShutter: config.rollingShutter)
        if config.dim {
            var r = SeededRNG(seed: config.seed, stream: 11)
            device.exposureS = r.uniform(0.5, 1.0) / device.frameRateHz
        }
        if config.phonePlane {
            // The camera's intrinsics as a phone reports them: at the full 1920-wide plane.
            let k = 1920.0 / Double(device.camera.width)
            func scaled(_ c: CameraIntrinsics) -> CameraIntrinsics {
                CameraIntrinsics(model: c.model, width: 1920, height: Int((Double(c.height) * k).rounded()), fx: c.fx * k, fy: c.fy * k, cx: c.cx * k, cy: c.cy * k, dist: c.dist)
            }
            device.camera = scaled(device.camera)
            device.reportedCamera = scaled(device.reportedCamera)
        }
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
        // Hands (optional) are extra points that move with the head and on their own. They come
        // after the scene's landmarks and draw from their own random stream, so a run without
        // hands is unchanged by their existence.
        var hands: [Hand] = []
        if config.hands {
            var handRng = SeededRNG(seed: config.seed, stream: 7)
            hands = [Hand.make(side: 1, rng: &handRng), Hand.make(side: -1, rng: &handRng)]
        }
        let handOf: [(hand: Int, point: Int)] = hands.enumerated().flatMap { h in h.element.points.indices.map { (h.offset, $0) } }
        let pointCount = scene.landmarks.count + handOf.count
        func point(_ i: Int, _ t: Double) -> V3 {
            if i < scene.landmarks.count { return scene.landmarks[i] }
            let (h, p) = handOf[i - scene.landmarks.count]
            let kin = traj.at(t)
            return kin.p + kin.q.rotate(hands[h].centre(t) + hands[h].points[p])
        }
        var trackOf = [Int64](repeating: -1, count: pointCount)
        var nextTrack: Int64 = 1
        var trackLandmarks: [Int] = []
        var frames: [(FeatureFrame, GroundTruthPose)] = []
        var lastFrameStamp = Int64.min
        var n = 0
        var captures: [Double] = []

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
            var visible = [(Double, Double)?](repeating: nil, count: pointCount)
            let midPose = cameraFromWorld(tCapture)
            for i in 0..<pointCount {
                var obs = observe(point(i, tCapture), midPose)
                if let o = obs, device.rollingShutterS > 0 {
                    // The row a point lands on sets its own capture time: three fixed-point steps
                    // with the exact pose at each (no small-motion approximation).
                    var cur = o
                    for _ in 0..<3 {
                        let tRow = tCapture + (cur.v / H - 0.5) * device.rollingShutterS
                        guard let again = observe(point(i, tRow), cameraFromWorld(tRow)) else { obs = nil; break }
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
                let start = featRng.int(max(1, pointCount))
                for j in 0..<pointCount {
                    if active >= device.featureCap { break }
                    let i = (start + j) % pointCount
                    if trackOf[i] < 0, visible[i] != nil, featRng.chance(0.6) {
                        trackOf[i] = nextTrack; nextTrack += 1; active += 1
                        trackLandmarks.append(i)
                    }
                }
            }
            for i in 0..<pointCount where trackOf[i] >= 0 {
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
            captures.append(tCapture)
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
        return SimRun(config: config, device: device, trajectory: traj, scene: scene, trace: VioTrace(header: header, events: events),
                      trackLandmarks: trackLandmarks, frameCaptureS: captures, handModels: hands)
    }
}
