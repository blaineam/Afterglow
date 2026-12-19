// SPDX-License-Identifier: AGPL-3.0-or-later
import AGVio
import Foundation
import simd

/// What the platform reports about the camera when it opens: a starting guess the core refines
/// online, never a per-model constant. Pixels of the image as delivered (u right, v down).
public struct ReportedCamera: Sendable, Equatable {
    public var width: Int
    public var height: Int
    public var fx, fy, cx, cy: Double
    public init(width: Int, height: Int, fx: Double, fy: Double, cx: Double, cy: Double) {
        self.width = width; self.height = height; self.fx = fx; self.fy = fy; self.cx = cx; self.cy = cy
    }

    /// From a 3x3 intrinsic matrix in the platform's column-major layout (fx at [0][0], fy at
    /// [1][1], cx, cy in the third column).
    public init(width: Int, height: Int, intrinsics k: simd_float3x3) {
        self.init(width: width, height: height, fx: Double(k.columns.0.x), fy: Double(k.columns.1.y),
                  cx: Double(k.columns.2.x), cy: Double(k.columns.2.y))
    }

    /// Only a field of view is known: a centred pinhole with square pixels.
    public init(width: Int, height: Int, horizontalFieldOfViewDegrees fov: Double) {
        let f = Double(width) / 2 / tan(fov * .pi / 180 / 2)
        self.init(width: width, height: height, fx: f, fy: f, cx: Double(width) / 2, cy: Double(height) / 2)
    }

    /// The core's camera: pinhole with radial-tangential distortion, coefficients zero to start
    /// (the platform reports none for a distortion-corrected stream; the core refines them).
    public var abi: ag_camera {
        var c = ag_camera()
        c.model = Int32(AG_CAMERA_RADTAN)
        c.width = Int32(width)
        c.height = Int32(height)
        c.fx = fx; c.fy = fy; c.cx = cx; c.cy = cy
        return c
    }
}

/// The fixed frame conventions between the platform and the core. These are axis definitions,
/// not measurements: what the mounting really is gets estimated online by the core.
public enum Frames {
    /// The core's camera (x right, y down, z forward) in the device's axes (CoreMotion: x along
    /// the short side, y along the long side towards the top, z out of the screen) for an image
    /// delivered in the sensor's own landscape orientation, where the app's existing convention
    /// is ARKit camera x = -device y, y = device x, z = device z, and the core's camera is the
    /// ARKit camera with y and z negated. A rotation of 180 degrees about (1, -1, 0).
    public static let deviceFromCoreCamera = simd_double3x3(rows: [SIMD3(0, -1, 0), SIMD3(-1, 0, 0), SIMD3(0, 0, -1)])
    /// The app's world (y up, ARKit's convention) from the core's world (z up).
    public static let appWorldFromCoreWorld = simd_double3x3(rows: [SIMD3(1, 0, 0), SIMD3(0, 0, 1), SIMD3(0, -1, 0)])
    /// The core's camera from the app's (ARKit) camera axes: x right, y up, z back.
    public static let coreCameraFromAppCamera = simd_double3x3(diagonal: SIMD3(1, -1, -1))

    /// The starting guess for imu_from_camera: the axis change above, no lever arm.
    public static var reportedImuFromCamera: ag_transform {
        var t = ag_transform()
        let q = simd_quatd(deviceFromCoreCamera)
        t.q = (q.imag.x, q.imag.y, q.imag.z, q.real)
        t.p = (0, 0, 0)
        return t
    }

    static func matrix(_ q: (Double, Double, Double, Double)) -> simd_double3x3 {
        simd_double3x3(simd_quatd(ix: q.0, iy: q.1, iz: q.2, r: q.3))
    }

    /// The app's camera transform (world-from-camera, y-up world, ARKit camera axes) from the
    /// core's world-from-IMU pose and its current imu-from-camera estimate.
    public static func appCameraTransform(pose: ag_pose, imuFromCamera: ag_transform) -> simd_float4x4 {
        let rWI = matrix((pose.q.0, pose.q.1, pose.q.2, pose.q.3))
        let pWI = SIMD3(pose.p.0, pose.p.1, pose.p.2)
        let rIC = matrix((imuFromCamera.q.0, imuFromCamera.q.1, imuFromCamera.q.2, imuFromCamera.q.3))
        let pIC = SIMD3(imuFromCamera.p.0, imuFromCamera.p.1, imuFromCamera.p.2)
        let rotation = appWorldFromCoreWorld * rWI * rIC * coreCameraFromAppCamera
        let position = appWorldFromCoreWorld * (pWI + rWI * pIC)
        let r = simd_float3x3(rotation.columns.0.float, rotation.columns.1.float, rotation.columns.2.float)
        var m = simd_float4x4(SIMD4(r.columns.0, 0), SIMD4(r.columns.1, 0), SIMD4(r.columns.2, 0), SIMD4(position.float, 1))
        m.columns.3.w = 1
        return m
    }
}

extension SIMD3 where Scalar == Double {
    var float: SIMD3<Float> { SIMD3<Float>(Float(x), Float(y), Float(z)) }
}

/// One feature track point as the front-end hands it over (see ag_feature in ag_vio.h).
public struct TrackedPoint: Sendable, Equatable {
    public var id: Int64
    public var u, v: Double
    public init(id: Int64, u: Double, v: Double) { self.id = id; self.u = u; self.v = v }
}

/// The core's health, as the app reads it.
public enum TrackerHealth: Int32, Sendable, CustomStringConvertible {
    case initialising = 0, good = 1, degraded = 2, lost = 3
    public var description: String {
        switch self { case .initialising: return "initialising"; case .good: return "good"; case .degraded: return "degraded"; case .lost: return "lost" }
    }
}

/// A pose the core gave, in the app's conventions.
public struct VioPose: Sendable {
    public var tNs: Int64
    /// World-from-camera, y-up world, ARKit camera axes.
    public var cameraTransform: simd_float4x4
    public var health: TrackerHealth
}

/// The tracker core behind its C ABI, for the app: platform samples in, app-convention poses
/// out. Not thread-safe: one owner calls it from one queue (or under one lock).
public final class VioBridge {
    private let handle: OpaquePointer
    private var features: [ag_feature] = []
    public private(set) var refusedImu = 0
    public private(set) var refusedFrames = 0

    /// `tracker` is AG_TRACKER_VIO by default. Nil if the core refuses the configuration.
    public convenience init?(camera: ReportedCamera, tracker: Int32 = Int32(AG_TRACKER_VIO),
                             imuFromCamera: ag_transform = Frames.reportedImuFromCamera, timeBudgetShare: Double? = nil) {
        self.init(coreCamera: camera.abi, tracker: tracker, imuFromCamera: imuFromCamera, timeBudgetShare: timeBudgetShare)
    }

    /// The same with the core's camera description itself (a model and distortion, for replay).
    public init?(coreCamera: ag_camera, tracker: Int32 = Int32(AG_TRACKER_VIO),
                 imuFromCamera: ag_transform = Frames.reportedImuFromCamera, timeBudgetShare: Double? = nil) {
        var c = ag_default_config()
        c.tracker = tracker
        c.camera = coreCamera
        c.imu_from_camera = imuFromCamera
        if let timeBudgetShare { c.time_budget_share = timeBudgetShare }
        guard let h = ag_create(&c) else { return nil }
        handle = h
        features.reserveCapacity(Int(c.max_features))
    }
    deinit { ag_destroy(handle) }

    public static var abiVersion: UInt32 { ag_abi_version() }
    /// AG_OK, for callers that do not import the core's header.
    public static let ok = Int32(AG_OK)
    /// What a caller with no core (it refused the configuration) may use as the result of a push.
    public static let noCore = Int32(AG_ERR_ARGUMENT)

    public func reset() { ag_reset(handle) }

    /// One paired IMU sample (core conventions). Returns AG_OK or an AG_ERR_*.
    @discardableResult public func push(_ s: PairedImuSample) -> Int32 {
        var g = (s.gyro.x, s.gyro.y, s.gyro.z), a = (s.accel.x, s.accel.y, s.accel.z)
        let rc = withUnsafePointer(to: &g) { gp in
            gp.withMemoryRebound(to: Double.self, capacity: 3) { gd in
                withUnsafePointer(to: &a) { ap in
                    ap.withMemoryRebound(to: Double.self, capacity: 3) { ag_push_imu(handle, s.tNs, gd, $0) }
                }
            }
        }
        if rc != AG_OK { refusedImu += 1 }
        return rc
    }

    /// One frame: its platform stamp (uncorrected), exposure and whatever feature tracks a
    /// front-end gave (none yet on the phone: the frame still teaches the core the frame timing).
    @discardableResult public func pushFrame(tNs: Int64, exposureNs: Int64, points: [TrackedPoint]) -> Int32 {
        features.removeAll(keepingCapacity: true)
        for p in points { features.append(ag_feature(id: p.id, u: p.u, v: p.v)) }
        let rc = features.withUnsafeBufferPointer { ag_push_features(handle, tNs, exposureNs, Int32($0.count), $0.baseAddress) }
        if rc != AG_OK { refusedFrames += 1 }
        return rc
    }

    /// Hands the core the image itself (8-bit luma, any size from 32 pixels, a whole-factor
    /// downscale of the configured camera or not): the core's front-end tracks features in it and
    /// feeds them to the filter as pushFrame would. Use one or the other per frame.
    @discardableResult public func pushImage(tNs: Int64, exposureNs: Int64, width: Int, height: Int, stride: Int,
                                             luma: UnsafePointer<UInt8>) -> Int32 {
        let rc = ag_push_image(handle, tNs, exposureNs, Int32(width), Int32(height), Int32(stride), luma)
        if rc != AG_OK { refusedFrames += 1 }
        return rc
    }

    /// The image front-end's counters for the last image (zeros before the first).
    public var frontEndStats: ag_frontend_stats {
        var s = ag_frontend_stats()
        _ = ag_get_frontend_stats(handle, &s)
        return s
    }

    public func setThermal(platformLevel: Int) { _ = ag_set_thermal(handle, ThermalLevel.core(fromPlatform: platformLevel)) }
    public func reportFrameCost(ns: Int64) { _ = ag_report_frame_cost(handle, max(ns, 0)) }

    public func rawPose(at tNs: Int64) -> ag_pose {
        var p = ag_pose()
        _ = ag_pose_at(handle, tNs, &p)
        return p
    }

    public var calibration: ag_calibration {
        var c = ag_calibration()
        _ = ag_get_calibration(handle, &c)
        return c
    }

    /// The camera's pose at `tNs` in the app's conventions, with the core's current mounting
    /// estimate (its starting guess until it has one).
    public func pose(at tNs: Int64) -> VioPose {
        let p = rawPose(at: tNs)
        let c = calibration
        return VioPose(tNs: tNs, cameraTransform: Frames.appCameraTransform(pose: p, imuFromCamera: c.imu_from_camera),
                       health: TrackerHealth(rawValue: p.health) ?? .lost)
    }

    /// The pose at `tNs` with the head's velocity, for the render thread's copy (VioSnapshot).
    public func snapshot(at tNs: Int64) -> VioSnapshot {
        let p = rawPose(at: tNs)
        let c = calibration
        let v = Frames.appWorldFromCoreWorld * SIMD3(p.v.0, p.v.1, p.v.2)
        return VioSnapshot(tNs: tNs, cameraTransform: Frames.appCameraTransform(pose: p, imuFromCamera: c.imu_from_camera),
                           health: TrackerHealth(rawValue: p.health) ?? .lost, velocity: v.float)
    }

    /// One line for the log: health, the rates and time offset found from the data, the budget.
    public func status(at tNs: Int64) -> String {
        let c = calibration
        let health = TrackerHealth(rawValue: rawPose(at: tNs).health) ?? .lost
        func f(_ x: Double, _ digits: Int) -> String { x.formatted(.number.precision(.fractionLength(digits)).grouping(.never)) }
        return "health \(health), IMU \(f(c.imu_rate_hz, 1)) Hz, frames \(f(c.frame_rate_hz, 1)) Hz (drops \(f(c.frame_drop_fraction * 100, 1))%), "
            + "time offset \(c.td_valid != 0 ? f(c.td_s * 1000, 1) + " ms" : "unknown"), "
            + "budget \(c.feature_budget) features every \(c.update_divisor) frame(s), thermal \(c.thermal), "
            + "scale sigma \(f(c.scale_sigma * 100, 1))%, refused \(c.rejected_samples)"
            + frontEndStatus
    }

    /// The image front-end's part of the status line (empty before the first image).
    private var frontEndStatus: String {
        let s = frontEndStats
        guard s.images > 0 else { return "" }
        func f(_ x: Double, _ digits: Int) -> String { x.formatted(.number.precision(.fractionLength(digits)).grouping(.never)) }
        return ", images \(s.images) at \(s.image_width)x\(s.image_height), \(s.features) features (\(s.tracked) tracked, \(s.detected) new), "
            + "noise \(f(s.noise_sigma, 1)), \(s.levels) levels r \(s.patch_radius), reduction 1/\(max(s.reduction, 1))"
    }
}
