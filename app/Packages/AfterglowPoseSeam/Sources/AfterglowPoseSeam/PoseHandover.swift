// SPDX-License-Identifier: AGPL-3.0-or-later
import simd

/// Which estimate the own-tracker source shows: the core's 6DoF pose while its health is good,
/// else the motion sensors' attitude (3DoF), the fallback the owner asked for when quality is
/// poor. The decision is from the core's own health only, never from the phone model.
public enum VioDisplay: Int, Sendable {
    case attitude3DoF = 0
    case core6DoF = 1

    public static func choose(health: TrackerHealth) -> VioDisplay {
        health == .good ? .core6DoF : .attitude3DoF
    }
}

/// The display decision with hysteresis. Health that flickers between good and degraded (at
/// the edge of one of the core's honesty checks) must not swap the shown pose back and forth:
/// each swap re-anchors the heading and origin (PoseHandover) and throws the shown translation
/// away. The 6DoF pose is shown once health has been good for `enterS` without a break; it is
/// left once health has not been good for `leaveS` without a break, and at once when the core
/// says lost (a pose it gave up on is never shown). Times are on the frames' own clock.
public struct VioDisplayGate: Sendable {
    public static let enterS = 1.0
    public static let leaveS = 0.25
    public private(set) var display = VioDisplay.attitude3DoF
    /// Changes of `display` so far (for the rate-limited log).
    public private(set) var changes = 0
    private var since: Double?

    public init() {}

    /// The display for the core's health at time `t` (seconds, non-decreasing).
    @discardableResult public mutating func update(health: TrackerHealth, at t: Double) -> VioDisplay {
        let want = VioDisplay.choose(health: health)
        if want == display || (health == .lost && display == .core6DoF) {
            since = nil
            if health == .lost && display == .core6DoF { display = .attitude3DoF; changes += 1 }
            return display
        }
        if since == nil { since = t }
        let wait = want == .core6DoF ? Self.enterS : Self.leaveS
        if let s = since, t - s >= wait {
            display = want
            changes += 1
            since = nil
        }
        return display
    }
}

/// What the capture queue publishes after each frame for the render thread, which must not call
/// into the core (the core is not thread-safe and the capture queue owns it): the core's pose at
/// the frame's time, its health and velocity. `transform(at:cameraTurn:)` carries the pose to a
/// display time: position by the velocity for at most `PoseExtrapolator.positionExtrapolationCap`
/// seconds either way (not at all above `maxTrustedSpeed`), rotation by the camera's own turn
/// between the two times (from the motion sensors' attitude), so the head's rotation is as fresh
/// as the 3DoF pose's.
public struct VioSnapshot: Sendable {
    public var tNs: Int64
    /// World-from-camera at tNs, y-up world, ARKit camera axes.
    public var cameraTransform: simd_float4x4
    public var health: TrackerHealth
    /// The head's velocity in the same world, metres per second.
    public var velocity: SIMD3<Float>

    public init(tNs: Int64, cameraTransform: simd_float4x4, health: TrackerHealth, velocity: SIMD3<Float>) {
        self.tNs = tNs; self.cameraTransform = cameraTransform; self.health = health; self.velocity = velocity
    }

    /// cameraTurn: camera(tNs)-from-camera(t) rotation, i.e. A(tNs)^-1 A(t) of a world-from-camera
    /// attitude A; nil keeps the rotation.
    public func transform(at t: Int64, cameraTurn: simd_quatf?) -> simd_float4x4 {
        var m = cameraTransform
        if let q = cameraTurn {
            let r = simd_float3x3(SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z), SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z),
                                  SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z)) * simd_float3x3(q)
            m.columns.0 = SIMD4(r.columns.0, 0); m.columns.1 = SIMD4(r.columns.1, 0); m.columns.2 = SIMD4(r.columns.2, 0)
        }
        let cap = PoseExtrapolator.positionExtrapolationCap
        let dt = max(-cap, min(cap, Float(Double(t - tNs) * 1e-9)))
        if simd_length(velocity) <= PoseExtrapolator.maxTrustedSpeed {
            let p = SIMD3(m.columns.3.x, m.columns.3.y, m.columns.3.z) + velocity * dt
            m.columns.3 = SIMD4(p, 1)
        }
        return m
    }

    /// The camera's turn between two world-from-camera attitudes, as `transform` wants it.
    public static func cameraTurn(from a: simd_float4x4, to b: simd_float4x4) -> simd_quatf {
        func rot(_ m: simd_float4x4) -> simd_quatf {
            simd_quatf(simd_float3x3(SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z), SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z),
                                     SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z)))
        }
        return (rot(a).inverse * rot(b)).normalized
    }
}

/// Keeps the shown head pose continuous when the estimate behind it changes. The two estimates
/// share gravity (both are level) but not heading or origin, so at a change the incoming
/// estimate is turned about the vertical and moved so the head stays where it was shown, and
/// keeps that offset until the next change. World y is up.
public struct PoseHandover: Sendable {
    public private(set) var offset = matrix_identity_float4x4
    public private(set) var shownSource: VioDisplay?
    public private(set) var handovers = 0
    private var lastShown: simd_float4x4?

    public init() {}

    /// The pose to show for `raw`, an estimate from `source`.
    public mutating func show(_ raw: simd_float4x4, from source: VioDisplay) -> simd_float4x4 {
        if source != shownSource {
            if let last = lastShown {
                let yaw = Self.heading(last) - Self.heading(raw)
                let turn = simd_float4x4(simd_quatf(angle: yaw, axis: SIMD3(0, 1, 0)))
                let from = SIMD3(raw.columns.3.x, raw.columns.3.y, raw.columns.3.z)
                let to = SIMD3(last.columns.3.x, last.columns.3.y, last.columns.3.z)
                offset = Self.translation(to) * turn * Self.translation(-from)
                handovers += 1
            } else {
                offset = matrix_identity_float4x4
            }
            shownSource = source
        }
        let shown = offset * raw
        lastShown = shown
        return shown
    }

    /// What `show` would return, without changing anything (for a reader that must not move
    /// the handover, such as the capture queue's pose for the hands).
    public func preview(_ raw: simd_float4x4, from source: VioDisplay) -> simd_float4x4 {
        var copy = self
        return copy.show(raw, from: source)
    }

    /// The heading of a camera transform: the angle about +y of its forward (-z) direction
    /// projected onto the floor, 0 for straight ahead (-z).
    public static func heading(_ m: simd_float4x4) -> Float {
        let forward = -SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z)
        return atan2(-forward.x, -forward.z)
    }

    static func translation(_ t: SIMD3<Float>) -> simd_float4x4 {
        var m = matrix_identity_float4x4
        m.columns.3 = SIMD4(t, 1)
        return m
    }
}
