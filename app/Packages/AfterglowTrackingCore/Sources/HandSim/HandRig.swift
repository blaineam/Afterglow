import Foundation
import simd

/// A self-authored articulated 21-joint hand (no MANO or any dataset): a palm with five fingers of
/// three fixed-length bones and a thumb of three, solved to reach a tip target (FABRIK). Joint order
/// is MediaPipe's, as the solver expects. Coordinates are ARKit's: x right, y up, the camera looks
/// down -z. At identity orientation the hand is seen as the wearer sees their own: the back of the
/// hand to the camera, fingers up along +y, a right hand's thumb on the right (+x), the fingers
/// curling away from the camera (-z).
public struct HandPose: Sendable {
    /// The palm's centre in world space, metres.
    public var position: SIMD3<Float>
    /// Radians: about y (turning the palm away from the camera), x (tipping the fingers away), z (rolling).
    public var yaw: Float, pitch: Float, roll: Float
    /// 0 straight, 1 about 80 degrees at each finger joint; the middle, ring and little fingers.
    public var curl: Float
    /// The index finger's own curl (a pinch bends it).
    public var indexCurl: Float
    /// Where the thumb tip is asked to be, metres sideways of the index tip, and in depth of it (real
    /// pinches are rarely in the image plane). The thumb has fixed bone lengths, so a target beyond its
    /// reach is reached as far as it goes; the truth measures the tips as they really are.
    public var tipGap: Float
    public var tipDepth: Float
    public init(position: SIMD3<Float>, yaw: Float = 0, pitch: Float = 0, roll: Float = 0,
                curl: Float = 0.1, indexCurl: Float = 0.1, tipGap: Float = 0.08, tipDepth: Float = 0) {
        self.position = position; self.yaw = yaw; self.pitch = pitch; self.roll = roll
        self.curl = curl; self.indexCurl = indexCurl; self.tipGap = tipGap; self.tipDepth = tipDepth
    }
}

public enum HandRig {
    /// One template unit in metres: 83.7 units is the palm's average landmark span, about 6 cm.
    public static let unit: Float = 0.00072
    static let palm = [0, 5, 9, 13, 17]

    /// The 21 joints in world space for a pose. `isRight` mirrors the layout; `scale` sizes the hand
    /// (a subject's hand against the template).
    public static func joints(_ pose: HandPose, isRight: Bool, scale: Float = 1) -> [SIMD3<Float>] {
        let u = unit * scale
        var p = [SIMD3<Float>](repeating: .zero, count: 21)
        p[0] = SIMD3(0, -130, 0) * u
        let xs: [Float] = [-45, -15, 15, 45]
        let lengths: [[Float]] = [[35, 25, 20], [38, 28, 22], [35, 26, 20], [30, 20, 18]]   // proximal, middle, distal
        let curlGain: [Float] = [1, 1, 0.9, 0.8]
        for f in 0..<4 {
            let base = 5 + f * 4
            var pos = SIMD3<Float>(xs[f], 0, 0) * u
            p[base] = pos
            var angle: Float = 0
            for k in 0..<3 {
                let c = (f == 0 ? pose.indexCurl : pose.curl) * curlGain[f] * 1.4
                angle += c * (k == 0 ? 0.7 : 1)
                pos += SIMD3(0, cosf(angle), sinf(angle)) * lengths[f][k] * u
                p[base + 1 + k] = pos
            }
        }
        // The thumb: a fixed base and three fixed-length bones solved to the tip's target.
        let thumbLengths: [Float] = [68 * u, 58 * u, 50 * u]
        let base = SIMD3<Float>(-52, -70, 0) * u
        p[1] = base
        let target = p[8] + SIMD3(-pose.tipGap, 0, pose.tipDepth)
        let chain = thumbChain(base: base, target: target, lengths: thumbLengths, bulge: 14 * u)
        p[2] = chain[0]; p[3] = chain[1]; p[4] = chain[2]
        // Mirror for a left hand, then centre on the palm and orient.
        if !isRight { for i in 0..<21 { p[i].x = -p[i].x } }
        var centre = SIMD3<Float>.zero
        for i in palm { centre += p[i] }
        centre /= Float(palm.count)
        // The template is drawn palm-to-camera; turn it round so the back of the hand faces the camera.
        let back = simd_float3x3(simd_quatf(angle: .pi, axis: SIMD3(0, 1, 0)))
        let r = rotation(yaw: pose.yaw, pitch: pose.pitch, roll: pose.roll) * back
        return p.map { r * ($0 - centre) + pose.position }
    }

    /// FABRIK: joints 2, 3 and the tip of a three-bone chain from a fixed base to a target; out of
    /// reach it stretches straight toward the target.
    static func thumbChain(base: SIMD3<Float>, target: SIMD3<Float>, lengths: [Float], bulge: Float) -> [SIMD3<Float>] {
        let reach = lengths.reduce(0, +)
        let toTarget = target - base
        let d = simd_length(toTarget)
        if d >= reach - 1e-6 {
            let dir = toTarget / max(d, 1e-9)
            var out: [SIMD3<Float>] = [], at = base
            for l in lengths { at += dir * l; out.append(at) }
            return out
        }
        var p = [base]
        for i in 1...3 { p.append(base + toTarget * (Float(i) / 3) + SIMD3(0, 0, bulge)) }
        p[3] = target
        for _ in 0..<80 {
            p[3] = target
            for i in stride(from: 2, through: 0, by: -1) { p[i] = p[i + 1] + simd_normalize(p[i] - p[i + 1]) * lengths[i] }
            p[0] = base
            for i in 0..<3 { p[i + 1] = p[i] + simd_normalize(p[i + 1] - p[i]) * lengths[i] }
        }
        return [p[1], p[2], p[3]]
    }

    static func rotation(yaw: Float, pitch: Float, roll: Float) -> simd_float3x3 {
        simd_float3x3(simd_quatf(angle: yaw, axis: SIMD3(0, 1, 0)))
            * simd_float3x3(simd_quatf(angle: pitch, axis: SIMD3(1, 0, 0)))
            * simd_float3x3(simd_quatf(angle: roll, axis: SIMD3(0, 0, 1)))
    }

    /// The tips' distance in metres, the thing a pinch is judged on.
    public static func tipDistance(_ joints: [SIMD3<Float>]) -> Float { simd_distance(joints[4], joints[8]) }
}

/// A pinhole camera: ARKit's wide camera at 1920x1440 by default.
public struct SimCamera: Sendable {
    public var width = 1920, height = 1440
    public var focal = SIMD2<Float>(1384, 1384)
    public var principal = SIMD2<Float>(960, 720)
    public init() {}

    /// A world point to pixels, given the camera's pose (camera to world); nil behind the camera.
    public func project(_ world: SIMD3<Float>, cameraToWorld: simd_float4x4) -> SIMD2<Float>? {
        let c = cameraToWorld.inverse * SIMD4(world, 1)
        guard c.z < -0.01 else { return nil }
        return SIMD2(principal.x + focal.x * c.x / -c.z, principal.y - focal.y * c.y / -c.z)
    }
    public func depth(_ world: SIMD3<Float>, cameraToWorld: simd_float4x4) -> Float {
        -(cameraToWorld.inverse * SIMD4(world, 1)).z
    }
    public func contains(_ p: SIMD2<Float>) -> Bool { p.x >= 0 && p.x < Float(width) && p.y >= 0 && p.y < Float(height) }
}
