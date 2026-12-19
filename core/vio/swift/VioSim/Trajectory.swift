// Head trajectories with exact ground truth. Every channel is an analytic function of time and
// is evaluated with second-order forward-mode derivatives (a "jet"), so velocity, acceleration
// and angular rate are exact, not finite differences.
// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

/// A value with its first and second time derivatives.
struct Jet {
    var v, d1, d2: Double
    init(_ v: Double, _ d1: Double = 0, _ d2: Double = 0) { self.v = v; self.d1 = d1; self.d2 = d2 }
    static func time(_ t: Double) -> Jet { Jet(t, 1, 0) }
    static func + (a: Jet, b: Jet) -> Jet { Jet(a.v + b.v, a.d1 + b.d1, a.d2 + b.d2) }
    static func - (a: Jet, b: Jet) -> Jet { Jet(a.v - b.v, a.d1 - b.d1, a.d2 - b.d2) }
    static func * (a: Jet, b: Jet) -> Jet {
        Jet(a.v * b.v, a.d1 * b.v + a.v * b.d1, a.d2 * b.v + 2 * a.d1 * b.d1 + a.v * b.d2)
    }
    static func * (a: Jet, s: Double) -> Jet { Jet(a.v * s, a.d1 * s, a.d2 * s) }
    static func + (a: Jet, s: Double) -> Jet { Jet(a.v + s, a.d1, a.d2) }
    static func += (a: inout Jet, b: Jet) { a = a + b }
}
func sin(_ a: Jet) -> Jet {
    let s = Foundation.sin(a.v), c = Foundation.cos(a.v)
    return Jet(s, c * a.d1, c * a.d2 - s * a.d1 * a.d1)
}
func cos(_ a: Jet) -> Jet {
    let s = Foundation.sin(a.v), c = Foundation.cos(a.v)
    return Jet(c, -s * a.d1, -s * a.d2 - c * a.d1 * a.d1)
}
/// Quintic smoothstep: 0 below 0, 1 above 1, with zero first and second derivative at both ends.
func smooth(_ x: Jet) -> Jet {
    if x.v <= 0 { return Jet(0) }
    if x.v >= 1 { return Jet(1) }
    let v = x.v
    let f = v * v * v * (10 + v * (-15 + 6 * v))
    let f1 = 30 * v * v * (1 - v) * (1 - v)
    let f2 = 60 * v * (1 - v) * (1 - 2 * v)
    return Jet(f, f1 * x.d1, f2 * x.d1 * x.d1 + f1 * x.d2)
}

/// amp * sin(2 pi f t + phase), faded in over `edge` seconds after t0 and out before t1.
public struct Wave: Equatable, Sendable {
    public var amp, freqHz, phase: Double
    public var t0 = 0.0, t1 = Double.infinity, edge = 1.0
    func eval(_ t: Jet) -> Jet {
        var w = smooth((t + -t0) * (1 / edge))
        if t1.isFinite { w = w * (Jet(1) - smooth((t + -(t1 - edge)) * (1 / edge))) }
        return sin(t * (2 * .pi * freqHz) + phase) * w * amp
    }
}
/// A smooth move of `amp` that starts at t0 and takes `dur` seconds (peak rate 1.875 amp / dur).
public struct Step: Equatable, Sendable {
    public var amp, t0, dur: Double
    func eval(_ t: Jet) -> Jet { smooth((t + -t0) * (1 / dur)) * amp }
}
public struct Channel: Equatable, Sendable {
    public var waves: [Wave] = []
    public var steps: [Step] = []
    func eval(_ t: Jet) -> Jet {
        var s = Jet(0)
        for w in waves { s += w.eval(t) }
        for st in steps { s += st.eval(t) }
        return s
    }
}
/// Walking a circle that starts at the origin heading +x, with step bob and sideways sway.
public struct Walk: Equatable, Sendable {
    public var radius, speed, bob, sway, stepHz: Double
    public var startAfter = 1.0
}

/// Exact kinematics of the IMU at one instant.
public struct Kinematics: Sendable {
    public var p, v, a: V3        // IMU origin in the world
    public var q: Quat            // world-from-head
    public var wHead: V3          // angular rate in the head frame, rad/s
    /// Specific force in the head frame (what an ideal accelerometer aligned with the head reads).
    public var fHead: V3 { q.conjugate.rotate(a + V3(0, 0, Trajectory.gravity)) }
}

/// Head frame: x forward, y left, z up. World: z up. Orientation is yaw (z), pitch (y), roll (x).
public struct Trajectory: Equatable, Sendable {
    public static let gravity = 9.80665
    public var x = Channel(), y = Channel(), z = Channel()
    public var yaw = Channel(), pitch = Channel(), roll = Channel()
    public var walk: Walk? = nil
    /// The IMU's place in the head frame, from the neck pivot the channels describe.
    public var lever = V3(0.09, 0, 0.07)
    /// Hold perfectly still for this long before anything starts (the whole motion is delayed).
    /// 0 for the scored suite: a real user does not hold still on request.
    public var quietStart = 0.0

    public func at(_ time: Double) -> Kinematics {
        // Every channel starts with zero value, rate and acceleration, so the delay joins smoothly.
        let t = time > quietStart ? Jet(time - quietStart, 1, 0) : Jet(0, 0, 0)
        var px = x.eval(t), py = y.eval(t), pz = z.eval(t)
        var psi = yaw.eval(t)
        let theta = pitch.eval(t), phi = roll.eval(t)
        if let w = walk {
            // Arc length s(t) eases in, so the walk starts from rest.
            let s = (t + -w.startAfter) * smooth((t + -w.startAfter) * 0.5) * (w.speed / w.radius)
            let on = smooth((t + -w.startAfter) * 0.5)
            let lateral = sin(t * (2 * .pi * w.stepHz / 2)) * on * w.sway
            let r = Jet(w.radius) - lateral     // sway is along the circle's radius: sideways to the heading
            px += sin(s) * r
            py += (Jet(w.radius) - cos(s) * r)
            pz += sin(t * (2 * .pi * w.stepHz)) * on * w.bob
            psi += s
        }
        // IMU position = pivot + R * lever, with R = Rz(yaw) Ry(pitch) Rx(roll), in jets.
        let l0 = Jet(lever.x), l1 = Jet(lever.y), l2 = Jet(lever.z)
        let cr = cos(phi), sr = sin(phi), cp = cos(theta), sp = sin(theta), cy = cos(psi), sy = sin(psi)
        let a0 = l0, a1 = l1 * cr - l2 * sr, a2 = l1 * sr + l2 * cr          // roll
        let b0 = a0 * cp + a2 * sp, b1 = a1, b2 = a2 * cp - a0 * sp          // pitch
        let c0 = b0 * cy - b1 * sy, c1 = b0 * sy + b1 * cy, c2 = b2          // yaw
        px += c0; py += c1; pz += c2
        // Body rates of a yaw-pitch-roll rotation.
        let w = V3(phi.d1 - psi.d1 * sp.v,
                   theta.d1 * cr.v + psi.d1 * cp.v * sr.v,
                   -theta.d1 * sr.v + psi.d1 * cp.v * cr.v)
        return Kinematics(p: V3(px.v, py.v, pz.v), v: V3(px.d1, py.d1, pz.d1), a: V3(px.d2, py.d2, pz.d2),
                          q: Quat(yaw: psi.v, pitch: theta.v, roll: phi.v), wHead: w)
    }
}

public enum MotionKind: String, CaseIterable, Sendable {
    case seatedLook, fastTurns, still, standingSway, walk, mixed
}

extension Trajectory {
    static func deg(_ d: Double) -> Double { d * .pi / 180 }

    /// A random trajectory of one kind. Every motion fades in from rest over the first second.
    public static func make(_ kind: MotionKind, duration: Double, rng: inout SeededRNG) -> Trajectory {
        var t = Trajectory()
        t.lever = V3(rng.uniform(0.06, 0.12), rng.uniform(-0.01, 0.01), rng.uniform(0.04, 0.10))
        func waves(_ n: Int, amp: ClosedRange<Double>, hz: ClosedRange<Double>, _ t0: Double = 0, _ t1: Double = .infinity, rng: inout SeededRNG) -> [Wave] {
            (0..<n).map { _ in
                Wave(amp: rng.uniform(amp.lowerBound, amp.upperBound) / Double(n), freqHz: rng.uniform(hz.lowerBound, hz.upperBound),
                     phase: rng.uniform(0, 2 * .pi), t0: t0, t1: t1)
            }
        }
        // Everyone has a tremor: 3 to 9 Hz, a few hundredths of a m/s^2 and well under a degree per second.
        for k in 0..<6 {
            let rot = k >= 3
            let hz = rng.uniform(3, 9), omega = 2 * .pi * hz
            let w = Wave(amp: rot ? deg(rng.uniform(0.2, 0.8)) / omega : rng.uniform(0.02, 0.08) / (omega * omega), freqHz: hz, phase: rng.uniform(0, 2 * .pi))
            switch k { case 0: t.x.waves.append(w); case 1: t.y.waves.append(w); case 2: t.z.waves.append(w)
            case 3: t.yaw.waves.append(w); case 4: t.pitch.waves.append(w); default: t.roll.waves.append(w) }
        }
        func look(_ scale: Double, _ t0: Double, _ t1: Double, rng: inout SeededRNG) {
            t.yaw.waves += waves(3, amp: deg(25 * scale)...deg(60 * scale), hz: 0.08...0.4, t0, t1, rng: &rng)
            t.pitch.waves += waves(2, amp: deg(8 * scale)...deg(22 * scale), hz: 0.08...0.35, t0, t1, rng: &rng)
            t.roll.waves += waves(2, amp: deg(2 * scale)...deg(7 * scale), hz: 0.1...0.4, t0, t1, rng: &rng)
            t.x.waves += waves(2, amp: 0.01...0.03, hz: 0.1...0.5, t0, t1, rng: &rng)
            t.y.waves += waves(2, amp: 0.01...0.03, hz: 0.1...0.5, t0, t1, rng: &rng)
            t.z.waves += waves(2, amp: 0.004...0.015, hz: 0.1...0.5, t0, t1, rng: &rng)
        }
        func turns(from t0: Double, to t1: Double, rng: inout SeededRNG) {
            var at = t0 + rng.uniform(0.3, 1.0), dir = rng.sign()
            while at < t1 - 1.0 {
                let amp = deg(rng.uniform(50, 120)), peak = deg(rng.uniform(150, 300))
                let dur = amp * 1.875 / peak
                t.yaw.steps.append(Step(amp: dir * amp, t0: at, dur: dur))
                dir = -dir
                at += dur + rng.uniform(0.8, 2.2)
            }
        }
        switch kind {
        case .seatedLook:
            look(1, 0, .infinity, rng: &rng)
        case .fastTurns:
            look(0.4, 0, .infinity, rng: &rng)
            turns(from: 1.0, to: duration, rng: &rng)
        case .still:
            t.x.waves += waves(1, amp: 0.0005...0.002, hz: 0.1...0.3, rng: &rng)
            t.yaw.waves += waves(1, amp: deg(0.1)...deg(0.5), hz: 0.1...0.3, rng: &rng)
        case .standingSway:
            t.x.waves += waves(2, amp: 0.02...0.05, hz: 0.2...0.5, rng: &rng)
            t.y.waves += waves(2, amp: 0.02...0.05, hz: 0.2...0.5, rng: &rng)
            t.z.waves += waves(1, amp: 0.003...0.008, hz: 0.2...0.5, rng: &rng)
            look(0.7, 0, .infinity, rng: &rng)
        case .walk:
            t.walk = Walk(radius: rng.uniform(0.6, 0.8), speed: rng.uniform(0.5, 1.0), bob: rng.uniform(0.012, 0.025),
                          sway: rng.uniform(0.008, 0.02), stepHz: rng.uniform(1.6, 2.0))
            look(0.35, 0, .infinity, rng: &rng)
        case .mixed:
            // Still, then looking around, then a lean forward and back (a reach), then fast turns.
            let q = duration / 4
            look(0.8, q, 2 * q + 1, rng: &rng)
            let lean = rng.uniform(0.15, 0.3), leanDur = rng.uniform(0.8, 1.4)
            t.x.steps.append(Step(amp: lean, t0: 2 * q + 0.5, dur: leanDur))
            t.z.steps.append(Step(amp: -lean * 0.3, t0: 2 * q + 0.5, dur: leanDur))
            t.pitch.steps.append(Step(amp: deg(15), t0: 2 * q + 0.5, dur: leanDur))
            let back = 3 * q - leanDur - 0.3
            t.x.steps.append(Step(amp: -lean, t0: back, dur: leanDur))
            t.z.steps.append(Step(amp: lean * 0.3, t0: back, dur: leanDur))
            t.pitch.steps.append(Step(amp: -deg(15), t0: back, dur: leanDur))
            look(0.3, 3 * q, .infinity, rng: &rng)
            turns(from: 3 * q, to: duration, rng: &rng)
        }
        return t
    }
}
