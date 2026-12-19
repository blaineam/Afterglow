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
