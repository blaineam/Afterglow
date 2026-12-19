// The tracker's data types on the Swift side. They mirror include/ag_vio.h one to one.
// SPDX-License-Identifier: AGPL-3.0-or-later
import AGVio
import Foundation

public enum CameraModel: String, Sendable, CaseIterable {
    case radtan            // pinhole with radial-tangential distortion: k1, k2, p1, p2, k3
    case kannalaBrandt     // equidistant fisheye: k1, k2, k3, k4
    var abi: Int32 { self == .radtan ? Int32(AG_CAMERA_RADTAN) : Int32(AG_CAMERA_KANNALA_BRANDT) }
}

/// Intrinsics with distortion. Pixels: u right, v down, origin at the corner of the top-left pixel.
public struct CameraIntrinsics: Equatable, Sendable {
    public var model: CameraModel
    public var width, height: Int
    public var fx, fy, cx, cy: Double
    public var dist: [Double]   // up to 8 coefficients, see CameraModel
    public init(model: CameraModel, width: Int, height: Int, fx: Double, fy: Double, cx: Double, cy: Double, dist: [Double] = []) {
        self.model = model; self.width = width; self.height = height
        self.fx = fx; self.fy = fy; self.cx = cx; self.cy = cy; self.dist = dist
    }
    public var abi: ag_camera {
        var c = ag_camera()
        c.model = model.abi; c.width = Int32(width); c.height = Int32(height)
        c.fx = fx; c.fy = fy; c.cx = cx; c.cy = cy
        withUnsafeMutableBytes(of: &c.dist) { raw in
            let d = raw.bindMemory(to: Double.self)
            for i in 0..<min(8, dist.count) { d[i] = dist[i] }
        }
        return c
    }
    /// A point in the camera frame (x right, y down, z forward) to pixels; nil if it does not project.
    public func project(_ p: V3) -> (u: Double, v: Double)? {
        var c = abi
        var pt = (p.x, p.y, p.z), uv = (0.0, 0.0)
        let ok = withUnsafePointer(to: &pt) { pp in
            pp.withMemoryRebound(to: Double.self, capacity: 3) { ppd in
                withUnsafeMutablePointer(to: &uv) { up in
                    up.withMemoryRebound(to: Double.self, capacity: 2) { ag_camera_project(&c, ppd, $0) }
                }
            }
        }
        return ok == 1 ? uv : nil
    }
    /// A pixel to a unit bearing in the camera frame.
    public func unproject(u: Double, v: Double) -> V3? {
        var c = abi
        var uv = (u, v), b = (0.0, 0.0, 0.0)
        let ok = withUnsafePointer(to: &uv) { up in
            up.withMemoryRebound(to: Double.self, capacity: 2) { upd in
                withUnsafeMutablePointer(to: &b) { bp in
                    bp.withMemoryRebound(to: Double.self, capacity: 3) { ag_camera_unproject(&c, upd, $0) }
                }
            }
        }
        return ok == 1 ? V3(b.0, b.1, b.2) : nil
    }
}

/// One gyro + accelerometer sample, in the IMU frame. Time is nanoseconds on the IMU clock.
public struct ImuSample: Equatable, Sendable {
    public var t: Int64
    public var gyro: V3     // rad/s
    public var accel: V3    // m/s^2, specific force (reads +g upward at rest)
    public init(t: Int64, gyro: V3, accel: V3) { self.t = t; self.gyro = gyro; self.accel = accel }
}

public struct Feature: Equatable, Sendable {
    public var id: Int64
    public var u, v: Double
    public init(id: Int64, u: Double, v: Double) { self.id = id; self.u = u; self.v = v }
}

/// A camera frame as feature tracks (no pixels). `t` is the frame's stamp; the capture happened
/// at t - td on the IMU clock, and td is not given to the tracker.
public struct FeatureFrame: Equatable, Sendable {
    public var t: Int64
    public var exposure: Int64
    public var features: [Feature]
    public init(t: Int64, exposure: Int64, features: [Feature]) { self.t = t; self.exposure = exposure; self.features = features }
}

/// A camera frame as 8-bit luma, for the pixel front-end (ag_push_image). Traces carry it beside them as PGM files (ImageTrace).
public struct ImageFrame: Sendable {
    public var t: Int64
    public var exposure: Int64
    public var width, height, stride: Int
    public var luma: [UInt8]
    public init(t: Int64, exposure: Int64, width: Int, height: Int, stride: Int, luma: [UInt8]) {
        self.t = t; self.exposure = exposure; self.width = width; self.height = height; self.stride = stride; self.luma = luma
    }
}

public enum Health: Int, Sendable {
    case initialising = 0, good = 1, degraded = 2, lost = 3
}

/// The tracker's output: world-from-IMU in a gravity-aligned world (z up; yaw and origin arbitrary).
public struct PoseSample: Equatable, Sendable {
    public var t: Int64
    public var p: V3
    public var q: Quat
    public var v: V3
    public var health: Health
    public init(t: Int64, p: V3, q: Quat, v: V3, health: Health) { self.t = t; self.p = p; self.q = q; self.v = v; self.health = health }
}

/// What the tracker has learned about the device (ag_calibration).
public struct CalibrationEstimate: Equatable, Sendable {
    public var imuRateHz = 0.0, frameRateHz = 0.0, frameDropFraction = 0.0, frameJitterS = 0.0
    public var tdS: Double? = nil
    public var camera: CameraIntrinsics? = nil
    public var imuFromCamera: RigidTransform? = nil
    public var featureBudget = 0, updateDivisor = 1, thermal = 0, rejectedSamples = 0
    // Rotation tracker only.
    public var tdRawS: Double? = nil            // the running estimate, valid or not yet
    public var tdSigmaS: Double? = nil
    public var gyroBias: V3? = nil
    public var gyroBiasValid = false
    public var visualScale: Double? = nil       // see ag_calibration.visual_scale
    public var keyframes = 0, visualUpdates = 0, loopClosures = 0, relocalisations = 0
    // 6DoF tracker only. The running camera and mounting estimates are given whether or not the
    // tracker calls them valid yet (`camera` and `imuFromCamera` above are set only when it does).
    public var cameraRaw: CameraIntrinsics? = nil
    public var imuFromCameraRaw: RigidTransform? = nil
    public var accelBias: V3? = nil
    public var accelBiasValid = false
    public var landmarks = 0, rememberedLandmarks = 0, zeroVelocityUpdates = 0
    public var scaleSigma: Double? = nil
    public var pixelSigma: Double? = nil
}
