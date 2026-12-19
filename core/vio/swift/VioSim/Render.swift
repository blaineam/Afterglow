// Images for the pixel front-end: the simulated scene rendered through the device's true lens,
// with sensor noise, exposure and gain changes, motion blur from the true motion over the
// exposure, rolling shutter when the device has it, and the hands as textured occluders.
//
// Everything here draws from its own random streams of the run's seed (8 and 9), so a run that
// renders nothing is byte for byte what it was before images existed, and one seed renders the
// same bytes every time. The ray casting itself is C++ (VioRender) for speed.
// SPDX-License-Identifier: AGPL-3.0-or-later
import AGVio
import Foundation
import VioRender

/// The imaging side of a simulated device. Drawn per seed: the image size is not the camera's
/// reported size (as on a phone, where the tracker gets a reduced copy of the luma), it spans
/// 320 to 1280 pixels wide, and the sensor's noise, brightness and fall-off all move.
public struct Imaging: Equatable, Sendable {
    public var width: Int, height: Int
    public var camera: CameraIntrinsics          // the true lens at the image's size
    public var brightness: Double                // grey level of white at the centre at the nominal exposure
    public var shot: Double                      // shot-noise variance per grey level
    public var read: Double                      // read noise, grey levels
    public var vignette: Double                  // fall-off at the corners
    public var gainWalk: Double                  // per-image log sigma of the automatic gain's drift
    public var aeStepProbability: Double         // per image: the auto exposure jumps
    public var sky: Double
    /// Bytes per row of the luma handed to the core (the width, or more for a padded plane).
    public var stride: Int = 0

    /// The scale between the configured camera's pixels and the image's, per axis: an integer
    /// box reduction when the image is one (what a platform downscale gives), else the ratio.
    /// The core's front-end uses the same rule (frontend.cpp, `reduction`).
    public static func reduction(_ cameraSize: Int, _ imageSize: Int) -> Double {
        let k = cameraSize / imageSize
        if k >= 1 && cameraSize - k * imageSize < k { return Double(k) }
        return Double(cameraSize) / Double(imageSize)
    }

    /// `phonePlane`: the image is the camera's full plane (its own size) with a padded row
    /// stride, as the app hands the phone's luma. `dim`: twice the noise (a dim room's gain).
    public static func random(seed: UInt64, device: Device, phonePlane: Bool = false, dim: Bool = false) -> Imaging {
        var r = SeededRNG(seed: seed, stream: 8)
        let cam = device.camera
        let drawn = Int(r.logUniform(320, 1280).rounded())
        let w = phonePlane ? cam.width : drawn
        let h = max(32, Int((Double(w) * Double(cam.height) / Double(cam.width)).rounded()))
        let sx = 1 / reduction(cam.width, w), sy = 1 / reduction(cam.height, h)
        let image = CameraIntrinsics(model: cam.model, width: w, height: h, fx: cam.fx * sx, fy: cam.fy * sy, cx: cam.cx * sx, cy: cam.cy * sy, dist: cam.dist)
        var im = Imaging(width: w, height: h, camera: image,
                         brightness: r.uniform(140, 260), shot: r.uniform(0.05, 0.6), read: r.uniform(0.5, 3.0),
                         vignette: r.uniform(0.1, 0.45), gainWalk: r.uniform(0.005, 0.03), aeStepProbability: r.uniform(0, 0.02),
                         sky: r.uniform(0.6, 0.95))
        // A padded plane: rows rounded up to 64 bytes and one block more (any padding must do).
        im.stride = phonePlane ? (w + 63) / 64 * 64 + 64 : w
        if dim { im.shot *= 4; im.read *= 2 }
        return im
    }
}

/// Renders the frames of one simulated run. Holds the scene as primitives and the per-frame
/// gain, so frames can be rendered in any order with the same result.
public final class ImageRenderer {
    public let imaging: Imaging
    let run: SimRun
    let handle: OpaquePointer
    var prims: [vr_prim] = []
    let gains: [Double]

    public init?(_ run: SimRun, imaging: Imaging? = nil) {
        let im = imaging ?? Imaging.random(seed: run.config.seed, device: run.device, phonePlane: run.config.phonePlane, dim: run.config.dim)
        var cam = im.camera.abi
        guard let h = vr_create(&cam) else { return nil }
        self.handle = h
        self.imaging = im
        self.run = run
        var r = SeededRNG(seed: run.config.seed, stream: 9)
        prims = ImageRenderer.scenePrims(run.scene, hands: run.handModels.count, rng: &r)
        // Gain: a slow drift with the odd step of the automatic exposure, per frame in order.
        var g = 1.0, list: [Double] = []
        for _ in run.frameCaptureS.indices {
            g *= exp(im.gainWalk * r.gauss())
            if r.chance(im.aeStepProbability) { g *= r.chance(0.5) ? 1.25 : 0.8 }
            g = min(1.5, max(0.6, g))
            list.append(g)
        }
        gains = list
    }
    deinit { vr_destroy(handle) }

    public var frameCount: Int { run.frameCaptureS.count }

    // MARK: Scene

    static func material(_ r: inout SeededRNG, scale: ClosedRange<Double>, contrast: ClosedRange<Double>, albedo: ClosedRange<Double> = 0.35...0.8,
                         cells: ClosedRange<Double> = 0...0.8, shade: ClosedRange<Double> = 0.55...1.0) -> vr_material {
        vr_material(seed: UInt32(truncatingIfNeeded: r.next()), scale: Float(r.logUniform(scale.lowerBound, scale.upperBound)),
                    contrast: Float(r.uniform(contrast.lowerBound, contrast.upperBound)), albedo: Float(r.uniform(albedo.lowerBound, albedo.upperBound)),
                    cells: Float(r.uniform(cells.lowerBound, cells.upperBound)), shade: Float(r.uniform(shade.lowerBound, shade.upperBound)))
    }
    static func prim(_ type: Int32, a: V3 = .zero, b: V3 = .zero, u: V3 = .zero, v: V3 = .zero, mats: [vr_material], hand: Int32 = -1) -> vr_prim {
        var p = vr_prim()
        p.type = type
        p.hand = hand
        p.a = (a.x, a.y, a.z); p.b = (b.x, b.y, b.z); p.u = (u.x, u.y, u.z); p.v = (v.x, v.y, v.z)
        withUnsafeMutableBytes(of: &p.mats) { raw in
            let m = raw.bindMemory(to: vr_material.self)
            for i in 0..<6 { m[i] = mats[min(i, mats.count - 1)] }
        }
        return p
    }

    /// The scene as textured primitives. Texture scale, contrast and pattern vary per surface,
    /// so some walls are busy and some nearly blank; the low-texture scene's walls are fainter
    /// than the sensor noise except for its one patch and a few marks.
    static func scenePrims(_ scene: Scene, hands: Int, rng r: inout SeededRNG) -> [vr_prim] {
        let L = scene.layout
        var out: [vr_prim] = []
        func roomMats(_ r: inout SeededRNG, contrast: ClosedRange<Double>) -> [vr_material] {
            (0..<6).map { face in material(&r, scale: 0.04...0.5, contrast: face == 5 ? contrast.lowerBound...max(contrast.lowerBound, contrast.upperBound * 0.5) : contrast) }
        }
        switch scene.kind {
        case .room:
            out.append(prim(Int32(VR_BOX_INSIDE), a: L.lo, b: L.hi, mats: roomMats(&r, contrast: 0.2...0.7)))
            for c in L.furniture {
                let mats = (0..<6).map { _ in material(&r, scale: 0.03...0.3, contrast: 0.2...0.7) }
                out.append(prim(Int32(VR_BOX), a: V3(c.x - 0.35, c.y - 0.35, L.lo.z), b: V3(c.x + 0.35, c.y + 0.35, c.z + 0.35), mats: mats))
            }
        case .lowTexture:
            out.append(prim(Int32(VR_BOX_INSIDE), a: L.lo, b: L.hi, mats: roomMats(&r, contrast: 0.004...0.015)))
            if let p = L.patch {
                out.append(prim(Int32(VR_RECT), a: V3(p.wallX - 0.002, p.cy, p.cz), b: V3(0.5, 0.4, 0), u: V3(0, 1, 0), v: V3(0, 0, 1),
                                mats: [material(&r, scale: 0.05...0.25, contrast: 0.4...0.8)]))
            }
            // The stray landmarks: small dark marks on the walls.
            for i in L.strays where i < scene.landmarks.count {
                let q = scene.landmarks[i]
                let half = r.uniform(0.03, 0.07)
                let m = material(&r, scale: 0.02...0.05, contrast: 0.1...0.3, albedo: 0.05...0.15, cells: 0...0)
                let eps = 0.003
                if abs(q.x - L.lo.x) < 1e-9 || abs(q.x - L.hi.x) < 1e-9 {
                    out.append(prim(Int32(VR_RECT), a: V3(q.x + (q.x == L.lo.x ? eps : -eps), q.y, q.z), b: V3(half, half, 0), u: V3(0, 1, 0), v: V3(0, 0, 1), mats: [m]))
                } else if abs(q.y - L.lo.y) < 1e-9 || abs(q.y - L.hi.y) < 1e-9 {
                    out.append(prim(Int32(VR_RECT), a: V3(q.x, q.y + (q.y == L.lo.y ? eps : -eps), q.z), b: V3(half, half, 0), u: V3(1, 0, 0), v: V3(0, 0, 1), mats: [m]))
                } else {
                    out.append(prim(Int32(VR_RECT), a: V3(q.x, q.y, q.z + (q.z == L.lo.z ? eps : -eps)), b: V3(half, half, 0), u: V3(1, 0, 0), v: V3(0, 1, 0), mats: [m]))
                }
            }
        case .near:
            out.append(prim(Int32(VR_BOX_INSIDE), a: L.lo, b: L.hi, mats: roomMats(&r, contrast: 0.15...0.5)))
            // A desk top and things on it, within the volume the landmarks were drawn in.
            out.append(prim(Int32(VR_BOX), a: V3(0.25, -0.7, -0.62), b: V3(1.0, 0.7, -0.57),
                            mats: (0..<6).map { _ in material(&r, scale: 0.03...0.2, contrast: 0.2...0.6) }))
            for _ in 0..<8 {
                let c = V3(r.uniform(0.32, 0.88), r.uniform(-0.55, 0.55), -0.57)
                let s = V3(r.uniform(0.03, 0.12), r.uniform(0.03, 0.12), r.uniform(0.02, 0.4))
                out.append(prim(Int32(VR_BOX), a: V3(c.x - s.x, c.y - s.y, c.z), b: V3(c.x + s.x, c.y + s.y, c.z + s.z),
                                mats: (0..<6).map { _ in material(&r, scale: 0.01...0.1, contrast: 0.2...0.8) }))
            }
        case .far:
            out.append(prim(Int32(VR_PLANE_Z), a: V3(0, 0, -L.eye), b: V3(40, 0, 0), mats: [material(&r, scale: 0.1...0.6, contrast: 0.2...0.6, cells: 0...0.3)]))
            let n = 16
            for k in 0..<n {
                let az = 2 * Double.pi * (Double(k) + r.uniform(-0.2, 0.2)) / Double(n)
                let rad = r.logUniform(8, 30), height = r.uniform(3, 15)
                let half = rad * tan(Double.pi / Double(n)) * 1.08
                out.append(prim(Int32(VR_RECT), a: V3(rad * cos(az), rad * sin(az), -L.eye + height / 2), b: V3(half, height / 2, 0),
                                u: V3(-sin(az), cos(az), 0), v: V3(0, 0, 1), mats: [material(&r, scale: 0.3...2.0, contrast: 0.2...0.6)]))
            }
        }
        // Hands: ellipsoids, thin front to back, longer than wide; skin with little texture.
        for i in 0..<hands {
            out.append(prim(Int32(VR_ELLIPSOID_CAM), b: V3(0.03, 0.045, 0.09), mats: [material(&r, scale: 0.015...0.04, contrast: 0.15...0.35, albedo: 0.45...0.7, cells: 0...0)], hand: Int32(i)))
        }
        return out
    }

    // MARK: Poses

    /// World-from-camera at simulation time t (true device).
    func cameraPose(_ t: Double) -> RigidTransform {
        let k = run.trajectory.at(t)
        return RigidTransform(q: (k.q * run.device.headFromImu).normalized, p: k.p) * run.device.imuFromCamera
    }
    static func pose(_ T: RigidTransform) -> vr_pose {
        var p = vr_pose()
        let m = matrix(T.q)
        p.R = (m[0], m[1], m[2], m[3], m[4], m[5], m[6], m[7], m[8])
        p.t = (T.p.x, T.p.y, T.p.z)
        return p
    }
    static func matrix(_ q: Quat) -> [Double] {
        let x = q.rotate(V3(1, 0, 0)), y = q.rotate(V3(0, 1, 0)), z = q.rotate(V3(0, 0, 1))
        return [x.x, y.x, z.x, x.y, y.y, z.y, x.z, y.z, z.z]
    }
    /// Hand i in the camera frame at time t (camera-from-hand).
    func handPose(_ i: Int, _ t: Double, camera T: RigidTransform) -> RigidTransform {
        let k = run.trajectory.at(t)
        let world = RigidTransform(q: k.q, p: k.p + k.q.rotate(run.handModels[i].centre(t)))
        return T.inverse * world
    }
    static func handPose(_ T: RigidTransform) -> vr_hand_pose {
        var p = vr_hand_pose()
        let m = matrix(T.q)
        p.R = (m[0], m[1], m[2], m[3], m[4], m[5], m[6], m[7], m[8])
        p.t = (T.p.x, T.p.y, T.p.z)
        return p
    }

    /// The capture time of image row fraction `f` (0 top, 1 bottom) of frame `i`, at exposure
    /// offset `e` seconds from the middle of the exposure.
    func time(frame i: Int, rowFraction f: Double, exposureOffset e: Double) -> Double {
        run.frameCaptureS[i] + (f - 0.5) * run.device.rollingShutterS + e
    }

    // MARK: Rendering

    /// Frame `i` of the run's trace (in order of the trace's frames), with the trace's stamp and
    /// exposure.
    public func render(frame i: Int, stamp: Int64, exposureNs: Int64) -> ImageFrame {
        let W = imaging.width, H = imaging.height
        let exposure = Double(exposureNs) * 1e-9
        // Sub-samples over the exposure: enough that the blur between two of them stays under
        // about two pixels (the lens blur after it smooths the steps).
        let mid = run.frameCaptureS[i]
        let k = run.trajectory.at(mid)
        let blurPx = length(k.wHead) * exposure * imaging.camera.fx
        let samples = max(1, min(12, Int((blurPx / 2).rounded(.up))))
        let knots = run.device.rollingShutterS > 0 ? 9 : 1
        var poses: [vr_pose] = []
        var hands: [vr_hand_pose] = []
        poses.reserveCapacity(samples * knots)
        for s in 0..<samples {
            let e = (Double(s) + 0.5) / Double(samples) * exposure - exposure / 2
            for kk in 0..<knots {
                let f = knots > 1 ? Double(kk) / Double(knots - 1) : 0.5
                poses.append(ImageRenderer.pose(cameraPose(time(frame: i, rowFraction: f, exposureOffset: e))))
            }
            let tMid = time(frame: i, rowFraction: 0.5, exposureOffset: e)
            let T = cameraPose(tMid)
            for h in run.handModels.indices { hands.append(ImageRenderer.handPose(handPose(h, tMid, camera: T))) }
        }
        let expRatio = exposure / run.device.exposureS
        var sensor = vr_sensor(brightness: imaging.brightness * expRatio * gains[i], shot: imaging.shot, read: imaging.read,
                               vignette: imaging.vignette, sky: imaging.sky, seed: run.config.seed &* 0x9E37_79B9 &+ UInt64(i) &* 0xD1B5_4A32_D192_ED03 &+ 77)
        var out = [UInt8](repeating: 0, count: W * H)
        let handCount = Int32(run.handModels.count)
        _ = prims.withUnsafeBufferPointer { pp in
            poses.withUnsafeBufferPointer { po in
                hands.withUnsafeBufferPointer { ho in
                    out.withUnsafeMutableBufferPointer { ob in
                        vr_render(handle, pp.baseAddress, Int32(pp.count), Int32(samples), Int32(knots), po.baseAddress,
                                  handCount, handCount > 0 ? ho.baseAddress : nil, &sensor, ob.baseAddress)
                    }
                }
            }
        }
        let S = max(W, imaging.stride)
        guard S > W else { return ImageFrame(t: stamp, exposure: exposureNs, width: W, height: H, stride: W, luma: out) }
        // The padding holds bytes the core must never read as image (a fixed pattern).
        var padded = [UInt8](repeating: 0xA5, count: S * H)
        for y in 0..<H { padded.replaceSubrange((y * S)..<(y * S + W), with: out[(y * W)..<(y * W + W)]) }
        return ImageFrame(t: stamp, exposure: exposureNs, width: W, height: H, stride: S, luma: padded)
    }

    // MARK: Ground truth of image points

    /// A point the front-end follows: on the world, or on hand `hand` (its local frame).
    public struct SurfacePoint: Equatable, Sendable {
        public var p: V3
        public var hand: Int
    }

    /// The camera-frame position of a surface point at time t.
    func cameraPoint(_ s: SurfacePoint, _ t: Double) -> V3 {
        let T = cameraPose(t)
        if s.hand < 0 { return T.inverse.apply(s.p) }
        return handPose(s.hand, t, camera: T).apply(s.p)
    }

    /// The surface under image pixel (x, y) of frame i, at that row's time, the middle of the
    /// exposure.
    public func surface(frame i: Int, x: Double, y: Double) -> SurfacePoint? {
        let t = time(frame: i, rowFraction: y / Double(imaging.height), exposureOffset: 0)
        let T = cameraPose(t)
        var pose = ImageRenderer.pose(T)
        let hands = run.handModels.indices.map { ImageRenderer.handPose(handPose($0, t, camera: T)) }
        var hit = (0.0, 0.0, 0.0)
        var hand: Int32 = -1
        let ok = prims.withUnsafeBufferPointer { pp in
            hands.withUnsafeBufferPointer { ho in
                withUnsafeMutablePointer(to: &hit) { hp in
                    hp.withMemoryRebound(to: Double.self, capacity: 3) {
                        vr_cast(handle, pp.baseAddress, Int32(pp.count), &pose, Int32(hands.count), hands.isEmpty ? nil : ho.baseAddress, x, y, $0, &hand)
                    }
                }
            }
        }
        return ok == 1 ? SurfacePoint(p: V3(hit.0, hit.1, hit.2), hand: Int(hand)) : nil
    }

    /// Where a surface point appears in image i (rolling shutter solved by three fixed-point
    /// steps, as the feature simulator does), and whether it is hidden behind something nearer.
    public func project(_ s: SurfacePoint, frame i: Int) -> (x: Double, y: Double, occluded: Bool)? {
        var f = 0.5
        var uv: (u: Double, v: Double)?
        for _ in 0..<3 {
            let pc = cameraPoint(s, time(frame: i, rowFraction: f, exposureOffset: 0))
            guard pc.z > 0.05, let p = imaging.camera.project(pc) else { return nil }
            uv = p
            f = min(1, max(0, p.v / Double(imaging.height)))
        }
        guard let p = uv, p.u >= 0, p.v >= 0, p.u < Double(imaging.width), p.v < Double(imaging.height) else { return nil }
        let pc = cameraPoint(s, time(frame: i, rowFraction: f, exposureOffset: 0))
        var occluded = false
        if let front = surface(frame: i, x: p.u, y: p.v) {
            let fc = cameraPoint(front, time(frame: i, rowFraction: f, exposureOffset: 0))
            occluded = length(fc) < length(pc) * 0.97 - 0.01
        }
        return (p.u, p.v, occluded)
    }
}
