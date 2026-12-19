// The Swift face of the C ABI, and deterministic replay of a trace through it.
// SPDX-License-Identifier: AGPL-3.0-or-later
import AGVio
import Foundation

public enum TrackerKind: String, Sendable, CaseIterable {
    case deadReckoning = "dead-reckoning"
    /// Orientation only: gyro held by the camera (plan M2). Position is not estimated.
    case rotation = "rotation"
    /// 6DoF from one camera and the IMU (plan M3).
    case vio = "vio"
    var abi: Int32 { self == .vio ? Int32(AG_TRACKER_VIO) : self == .rotation ? Int32(AG_TRACKER_ROTATION) : Int32(AG_TRACKER_DEAD_RECKONING) }
    public var estimatesPosition: Bool { self != .rotation }
}

public final class Tracker {
    private let handle: OpaquePointer
    public let kind: TrackerKind

    /// `camera` and `imuFromCamera` are the platform's report: a starting guess, not truth.
    /// `timeBudgetShare`: the part of a frame interval the tracker may spend (nil = the default).
    public init?(kind: TrackerKind = .deadReckoning, camera: CameraIntrinsics, imuFromCamera: RigidTransform, timeBudgetShare: Double? = nil) {
        var c = ag_default_config()
        c.tracker = kind.abi
        if let timeBudgetShare { c.time_budget_share = timeBudgetShare }
        c.camera = camera.abi
        c.imu_from_camera = Tracker.abi(imuFromCamera)
        guard let h = ag_create(&c) else { return nil }
        handle = h
        self.kind = kind
    }
    deinit { ag_destroy(handle) }

    static func abi(_ t: RigidTransform) -> ag_transform {
        var o = ag_transform()
        o.q = (t.q.x, t.q.y, t.q.z, t.q.w)
        o.p = (t.p.x, t.p.y, t.p.z)
        return o
    }

    public func reset() { ag_reset(handle) }

    @discardableResult public func push(_ s: ImuSample) -> Int32 {
        var g = (s.gyro.x, s.gyro.y, s.gyro.z), a = (s.accel.x, s.accel.y, s.accel.z)
        return withUnsafePointer(to: &g) { gp in
            gp.withMemoryRebound(to: Double.self, capacity: 3) { gd in
                withUnsafePointer(to: &a) { ap in
                    ap.withMemoryRebound(to: Double.self, capacity: 3) { ag_push_imu(handle, s.t, gd, $0) }
                }
            }
        }
    }
    @discardableResult public func push(_ f: FeatureFrame) -> Int32 {
        let feats = f.features.map { ag_feature(id: $0.id, u: $0.u, v: $0.v) }
        return feats.withUnsafeBufferPointer { ag_push_features(handle, f.t, f.exposure, Int32($0.count), $0.baseAddress) }
    }
    @discardableResult public func push(_ f: ImageFrame) -> Int32 {
        f.luma.withUnsafeBufferPointer { ag_push_image(handle, f.t, f.exposure, Int32(f.width), Int32(f.height), Int32(f.stride), $0.baseAddress) }
    }
    /// What the core's front-end did with the last image (ABI 4).
    public var frontEndStats: ag_frontend_stats {
        var s = ag_frontend_stats()
        ag_get_frontend_stats(handle, &s)
        return s
    }
    /// The tracks of the last image, in the configured camera's pixels.
    public func tracks() -> [Feature] {
        var buf = [ag_feature](repeating: ag_feature(), count: 320)
        var n: Int32 = 0
        buf.withUnsafeMutableBufferPointer { _ = ag_get_tracks(handle, Int32($0.count), $0.baseAddress, &n) }
        return buf.prefix(Int(n)).map { Feature(id: $0.id, u: $0.u, v: $0.v) }
    }
    @discardableResult public func setThermal(_ level: Int) -> Int32 { ag_set_thermal(handle, Int32(level)) }
    @discardableResult public func reportFrameCost(ns: Int64) -> Int32 { ag_report_frame_cost(handle, ns) }

    public func pose(at t: Int64) -> PoseSample {
        var o = ag_pose()
        ag_pose_at(handle, t, &o)
        return PoseSample(t: t, p: V3(o.p.0, o.p.1, o.p.2), q: Quat(x: o.q.0, y: o.q.1, z: o.q.2, w: o.q.3),
                          v: V3(o.v.0, o.v.1, o.v.2), health: Health(rawValue: Int(o.health)) ?? .lost)
    }

    public var calibration: CalibrationEstimate {
        var c = ag_calibration()
        ag_get_calibration(handle, &c)
        var e = CalibrationEstimate()
        e.imuRateHz = c.imu_rate_hz; e.frameRateHz = c.frame_rate_hz
        e.frameDropFraction = c.frame_drop_fraction; e.frameJitterS = c.frame_jitter_s
        if c.td_valid != 0 { e.tdS = c.td_s }
        if kind != .deadReckoning {
            e.tdRawS = c.td_s; e.tdSigmaS = c.td_sigma_s
            e.gyroBias = V3(c.gyro_bias.0, c.gyro_bias.1, c.gyro_bias.2); e.gyroBiasValid = c.gyro_bias_valid != 0
            e.visualScale = c.visual_scale
            e.keyframes = Int(c.keyframes); e.visualUpdates = Int(c.visual_updates)
            e.loopClosures = Int(c.loop_closures); e.relocalisations = Int(c.relocalisations)
        }
        let d = withUnsafeBytes(of: c.camera.dist) { Array($0.bindMemory(to: Double.self)) }
        let cam = CameraIntrinsics(model: c.camera.model == Int32(AG_CAMERA_RADTAN) ? .radtan : .kannalaBrandt, width: Int(c.camera.width), height: Int(c.camera.height),
                                   fx: c.camera.fx, fy: c.camera.fy, cx: c.camera.cx, cy: c.camera.cy, dist: d)
        let x = c.imu_from_camera
        let extrinsic = RigidTransform(q: Quat(x: x.q.0, y: x.q.1, z: x.q.2, w: x.q.3), p: V3(x.p.0, x.p.1, x.p.2))
        if c.camera_valid != 0 { e.camera = cam }
        if c.extrinsic_valid != 0 { e.imuFromCamera = extrinsic }
        if kind == .vio {
            e.cameraRaw = cam; e.imuFromCameraRaw = extrinsic
            e.accelBias = V3(c.accel_bias.0, c.accel_bias.1, c.accel_bias.2); e.accelBiasValid = c.accel_bias_valid != 0
            e.landmarks = Int(c.landmarks); e.rememberedLandmarks = Int(c.remembered_landmarks)
            e.zeroVelocityUpdates = Int(c.zero_velocity_updates)
            e.scaleSigma = c.scale_sigma; e.pixelSigma = c.pixel_sigma
        }
        e.featureBudget = Int(c.feature_budget); e.updateDivisor = Int(c.update_divisor)
        e.thermal = Int(c.thermal); e.rejectedSamples = Int(c.rejected_samples)
        return e
    }
}

/// What a replay produced: one pose per frame (asked at the frame's stamp, right after the frame
/// was pushed) and what the tracker learned about the device. `encoded()` is the deterministic
/// output two replays of one trace must agree on, byte for byte.
public struct ReplayResult: Equatable, Sendable {
    public var tracker: TrackerKind
    public var poses: [PoseSample]
    public var calibration: CalibrationEstimate
    /// Wall-clock time spent inside the tracker per frame, seconds. Measured only on request and
    /// never part of `encoded()`: it is the one thing here that is not deterministic.
    public var secondsPerFrame: Double? = nil

    public func encoded() -> String {
        var out = "{\"type\":\"header\",\"format\":\"afterglow-vio-out/1\",\"tracker\":\(jsonString(tracker.rawValue)),\"abi\":\(ag_abi_version())}\n"
        for p in poses {
            out += "{\"type\":\"pose\",\"t\":\(p.t),\"health\":\(p.health.rawValue),\"p\":\(arr(p.p)),\"q\":\(arr(p.q)),\"v\":\(arr(p.v))}\n"
        }
        let c = calibration
        // What only the rotation tracker estimates is appended for it alone, so the output of
        // the dead-reckoning tracker keeps its form.
        var extra = ""
        if tracker == .rotation, let b = c.gyroBias {
            extra = ",\"tdRaw\":\(num(c.tdRawS ?? 0)),\"tdSigma\":\(num(c.tdSigmaS ?? 0)),\"gyroBias\":\(arr(b)),\"gyroBiasValid\":\(c.gyroBiasValid),\"visualScale\":\(num(c.visualScale ?? 0)),\"extrinsicQ\":\(c.imuFromCamera.map { arr($0.q) } ?? "null"),\"keyframes\":\(c.keyframes),\"visualUpdates\":\(c.visualUpdates),\"loopClosures\":\(c.loopClosures),\"relocalisations\":\(c.relocalisations)"
        }
        if tracker == .vio, let cam = c.cameraRaw, let x = c.imuFromCameraRaw, let bg = c.gyroBias, let ba = c.accelBias {
            extra = ",\"tdRaw\":\(num(c.tdRawS ?? 0)),\"tdSigma\":\(num(c.tdSigmaS ?? 0)),\"gyroBias\":\(arr(bg)),\"accelBias\":\(arr(ba)),\"camera\":[\(([cam.fx, cam.fy, cam.cx, cam.cy] + cam.dist.prefix(4)).map(num).joined(separator: ","))],\"extrinsicQ\":\(arr(x.q)),\"extrinsicP\":\(arr(x.p)),\"landmarks\":\(c.landmarks),\"remembered\":\(c.rememberedLandmarks),\"scaleSigma\":\(num(c.scaleSigma ?? 1)),\"pixelSigma\":\(num(c.pixelSigma ?? 0)),\"visualUpdates\":\(c.visualUpdates),\"recalls\":\(c.loopClosures),\"restarts\":\(c.relocalisations),\"zeroVelocity\":\(c.zeroVelocityUpdates)"
        }
        out += "{\"type\":\"calibration\",\"imuHz\":\(num(c.imuRateHz)),\"frameHz\":\(num(c.frameRateHz)),\"frameDrop\":\(num(c.frameDropFraction)),\"frameJitter\":\(num(c.frameJitterS)),\"td\":\(c.tdS.map(num) ?? "null"),\"featureBudget\":\(c.featureBudget),\"updateDivisor\":\(c.updateDivisor),\"thermal\":\(c.thermal),\"rejected\":\(c.rejectedSamples)\(extra)}\n"
        return out
    }
}

public enum Replay {
    /// Feeds the trace to a fresh tracker in file order. Ground truth lines are skipped: the
    /// tracker never sees them. Returns nil if the tracker refuses the header's configuration.
    public static func run(_ trace: VioTrace, tracker kind: TrackerKind = .deadReckoning, measureRuntime: Bool = false, timeBudgetShare: Double? = nil) -> ReplayResult? {
        guard let tracker = Tracker(kind: kind, camera: trace.header.camera, imuFromCamera: trace.header.imuFromCamera, timeBudgetShare: timeBudgetShare) else { return nil }
        var poses: [PoseSample] = []
        let clock = ContinuousClock()
        var spent = Duration.zero
        func timed(_ body: () -> Void) {
            if measureRuntime { spent += clock.measure(body) } else { body() }
        }
        for e in trace.events {
            switch e {
            case .imu(let s): timed { tracker.push(s) }
            case .frame(let f):
                timed {
                    tracker.push(f)
                    poses.append(tracker.pose(at: f.t))
                }
            case .thermal(_, let level): tracker.setThermal(level)
            case .cost(_, let ns): tracker.reportFrameCost(ns: ns)
            case .groundTruth: break
            }
        }
        var r = ReplayResult(tracker: kind, poses: poses, calibration: tracker.calibration)
        if measureRuntime, !poses.isEmpty {
            let c = spent.components
            r.secondsPerFrame = (Double(c.seconds) + Double(c.attoseconds) * 1e-18) / Double(poses.count)
        }
        return r
    }

    /// The same replay with pixels: every frame of the trace is replaced by the image `image`
    /// returns for it (frame index in trace order, and the frame), which goes through the core's
    /// own front-end (ag_push_image); the trace's feature tracks are not used. `observe` sees
    /// the image and the tracker after each image (for front-end metrics). Images are made on demand, so a
    /// long run never holds them all. Returns nil if the tracker refuses the configuration.
    public static func runImages(_ trace: VioTrace, tracker kind: TrackerKind = .vio, measureRuntime: Bool = false, timeBudgetShare: Double? = nil,
                                 image: (Int, FeatureFrame) -> ImageFrame?, observe: ((Int, ImageFrame, Tracker) -> Void)? = nil,
                                 cost: ((ImageFrame, Tracker) -> Int64)? = nil) -> ReplayResult? {
        guard let tracker = Tracker(kind: kind, camera: trace.header.camera, imuFromCamera: trace.header.imuFromCamera, timeBudgetShare: timeBudgetShare) else { return nil }
        var poses: [PoseSample] = []
        let clock = ContinuousClock()
        var spent = Duration.zero
        var index = 0
        for e in trace.events {
            switch e {
            case .imu(let s):
                if measureRuntime { spent += clock.measure { tracker.push(s) } } else { tracker.push(s) }
            case .frame(let f):
                defer { index += 1 }
                guard let img = image(index, f) else { continue }
                if measureRuntime {
                    spent += clock.measure { tracker.push(img); poses.append(tracker.pose(at: f.t)) }
                } else {
                    tracker.push(img)
                    poses.append(tracker.pose(at: f.t))
                }
                observe?(index, img, tracker)
                if let cost { tracker.reportFrameCost(ns: cost(img, tracker)) }
            case .thermal(_, let level): tracker.setThermal(level)
            case .cost(_, let ns): tracker.reportFrameCost(ns: ns)
            case .groundTruth: break
            }
        }
        var r = ReplayResult(tracker: kind, poses: poses, calibration: tracker.calibration)
        if measureRuntime, !poses.isEmpty {
            let c = spent.components
            r.secondsPerFrame = (Double(c.seconds) + Double(c.attoseconds) * 1e-18) / Double(poses.count)
        }
        return r
    }
}
