// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

public typealias V3 = SIMD3<Double>

@inlinable public func dot(_ a: V3, _ b: V3) -> Double { (a * b).sum() }
@inlinable public func cross(_ a: V3, _ b: V3) -> V3 {
    V3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
}
@inlinable public func length(_ a: V3) -> Double { dot(a, a).squareRoot() }

/// Hamilton quaternion, a-from-b, stored x, y, z, w like the C ABI.
public struct Quat: Equatable, Sendable {
    public var x, y, z, w: Double
    public init(x: Double, y: Double, z: Double, w: Double) { self.x = x; self.y = y; self.z = z; self.w = w }
    public static let identity = Quat(x: 0, y: 0, z: 0, w: 1)

    public init(axis: V3, angle: Double) {
        let s = sin(angle / 2)
        self.init(x: axis.x * s, y: axis.y * s, z: axis.z * s, w: cos(angle / 2))
    }
    /// world-from-body for yaw about z, then pitch about y, then roll about x.
    public init(yaw: Double, pitch: Double, roll: Double) {
        self = Quat(axis: V3(0, 0, 1), angle: yaw) * Quat(axis: V3(0, 1, 0), angle: pitch) * Quat(axis: V3(1, 0, 0), angle: roll)
    }
    /// Rotation vector.
    public init(rotationVector r: V3) {
        let a = length(r)
        self = a < 1e-12 ? Quat(x: r.x / 2, y: r.y / 2, z: r.z / 2, w: 1).normalized : Quat(axis: r / a, angle: a)
    }
    public var conjugate: Quat { Quat(x: -x, y: -y, z: -z, w: w) }
    public var normalized: Quat {
        let n = (x * x + y * y + z * z + w * w).squareRoot()
        return Quat(x: x / n, y: y / n, z: z / n, w: w / n)
    }
    public static func * (a: Quat, b: Quat) -> Quat {
        Quat(x: a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
             y: a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
             z: a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
             w: a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z)
    }
    public func rotate(_ v: V3) -> V3 {
        let u = V3(x, y, z)
        let t = 2 * cross(u, v)
        return v + w * t + cross(u, t)
    }
    /// The rotation angle, 0 to pi.
    public var angle: Double { 2 * atan2((x * x + y * y + z * z).squareRoot(), abs(w)) }
    /// Rotation about world z of this rotation (exact when it is a pure yaw).
    public var yaw: Double { atan2(2 * (w * z + x * y), 1 - 2 * (y * y + z * z)) }
    public var array: [Double] { [x, y, z, w] }
}

/// Rigid transform a-from-b: x_a = q x_b + p.
public struct RigidTransform: Equatable, Sendable {
    public var q: Quat
    public var p: V3
    public init(q: Quat = .identity, p: V3 = .zero) { self.q = q; self.p = p }
    public func apply(_ x: V3) -> V3 { q.rotate(x) + p }
    public var inverse: RigidTransform { RigidTransform(q: q.conjugate, p: -q.conjugate.rotate(p)) }
    public static func * (a: RigidTransform, b: RigidTransform) -> RigidTransform {
        RigidTransform(q: (a.q * b.q).normalized, p: a.q.rotate(b.p) + a.p)
    }
}

/// Largest-eigenvalue eigenvector of a symmetric 4x4 matrix (row-major), by Jacobi rotations.
/// Fixed sweep count, so it is deterministic.
func dominantEigenvector4(_ input: [Double]) -> [Double] {
    var a = input
    var v = [Double](repeating: 0, count: 16)
    for i in 0..<4 { v[i * 4 + i] = 1 }
    for _ in 0..<60 {
        var off = 0.0
        for p in 0..<4 { for q in (p + 1)..<4 { off += a[p * 4 + q] * a[p * 4 + q] } }
        if off < 1e-30 { break }
        for p in 0..<3 {
            for q in (p + 1)..<4 {
                let apq = a[p * 4 + q]
                if abs(apq) < 1e-300 { continue }
                let theta = (a[q * 4 + q] - a[p * 4 + p]) / (2 * apq)
                let t = (theta >= 0 ? 1.0 : -1.0) / (abs(theta) + (theta * theta + 1).squareRoot())
                let c = 1 / (t * t + 1).squareRoot(), s = t * c
                for k in 0..<4 {
                    let akp = a[k * 4 + p], akq = a[k * 4 + q]
                    a[k * 4 + p] = c * akp - s * akq
                    a[k * 4 + q] = s * akp + c * akq
                }
                for k in 0..<4 {
                    let apk = a[p * 4 + k], aqk = a[q * 4 + k]
                    a[p * 4 + k] = c * apk - s * aqk
                    a[q * 4 + k] = s * apk + c * aqk
                }
                for k in 0..<4 {
                    let vkp = v[k * 4 + p], vkq = v[k * 4 + q]
                    v[k * 4 + p] = c * vkp - s * vkq
                    v[k * 4 + q] = s * vkp + c * vkq
                }
            }
        }
    }
    var best = 0
    for i in 1..<4 where a[i * 4 + i] > a[best * 4 + best] { best = i }
    return (0..<4).map { v[$0 * 4 + best] }
}
