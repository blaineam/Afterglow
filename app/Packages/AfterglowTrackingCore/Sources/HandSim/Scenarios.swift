import Foundation
import simd

/// One hand's script: where it is and how it is posed over time; nil means it is not in the scene.
public struct HandScript: Sendable {
    public var id: Int
    public var isRight: Bool
    public var scale: Float = 1
    public var pose: @Sendable (Double) -> HandPose?
    public init(id: Int, isRight: Bool, scale: Float = 1, pose: @escaping @Sendable (Double) -> HandPose?) {
        self.id = id; self.isRight = isRight; self.scale = scale; self.pose = pose
    }
}

/// A scripted scene with the documented failure it is there to reproduce (or a plain case).
public struct Scenario: Sendable {
    public var name: String
    public var duration: Double
    public var hands: [HandScript]
    public var camera: @Sendable (Double) -> simd_float4x4 = { _ in matrix_identity_float4x4 }
    /// Hand ids the detector is forced to miss at this time (an occluder, a fist).
    public var blind: @Sendable (Double) -> Set<Int> = { _ in [] }
    /// What it covers, for the report; names the KNOWN_ISSUES entry where there is one.
    public var note: String
    /// Also run with the WebXR profile (four results to start a pinch).
    public var webxr = false
}

enum Ramp {
    static func smooth(_ t: Double, _ a: Double, _ b: Double) -> Float {
        let x = Float(min(max((t - a) / (b - a), 0), 1))
        return x * x * (3 - 2 * x)
    }
    /// Thumb-to-index gap, metres, for pinches over the given [start, end] intervals: open at 7 cm,
    /// closing over 0.15 s to 0.5 cm, opening again over 0.15 s.
    static func gap(_ t: Double, _ pinches: [ClosedRange<Double>], open: Float = 0.07) -> Float {
        var g = open
        for p in pinches {
            let closing = smooth(t, p.lowerBound - 0.15, p.lowerBound)
            let opening = smooth(t, p.upperBound, p.upperBound + 0.15)
            g = min(g, open + (0.005 - open) * (closing - opening))
        }
        return g
    }
}

public enum Scenarios {
    static func pose(_ x: Float, _ y: Float = 0, depth d: Float = 0.45, yaw: Float = 0, roll: Float = 0, gap: Float = 0.07,
                     curl: Float = 0.1, indexCurl: Float? = nil, pitch: Float = 0, tipDepth: Float = 0) -> HandPose {
        // A pinch bends the index finger: the more closed the gap, the more curl.
        let bend = indexCurl ?? (0.1 + 0.4 * max(0, 1 - gap / 0.07))
        return HandPose(position: SIMD3(x, y, -d), yaw: yaw, pitch: pitch, roll: roll, curl: curl, indexCurl: bend, tipGap: gap, tipDepth: tipDepth)
    }

    public static let all: [Scenario] = {
        var list: [Scenario] = []
        func add(_ s: Scenario) { list.append(s) }

        let holdPinches: [ClosedRange<Double>] = [1.5...3.0, 4.5...5.5, 7.0...9.0]
        add(Scenario(name: "pinch_hold_drag", duration: 10,
                     hands: [HandScript(id: 0, isRight: true) { t in pose(0.12 * sinf(Float(t) * 0.8), 0.02, gap: Ramp.gap(t, holdPinches)) }],
                     note: "Pinch, hold and drag three times: onset and release latency, recall and precision.", webxr: true))

        add(Scenario(name: "wave_no_pinch", duration: 6,
                     hands: [HandScript(id: 0, isRight: true) { t in
                         pose(0.18 * sinf(Float(t) * 2 * .pi * 1.5), 0, roll: 0.4 * sinf(Float(t) * 9),
                              gap: 0.07 + 0.015 * sinf(Float(t) * 5), curl: 0.2) }],
                     note: "A waving open hand: any pinch is a false one.", webxr: true))

        add(Scenario(name: "edge_exit_return", duration: 9,
                     hands: [HandScript(id: 0, isRight: true) { t in
                         let x = 0.55 * (Ramp.smooth(t, 3, 4) - Ramp.smooth(t, 5.5, 6.5))
                         return pose(x, gap: Ramp.gap(t, [1.0...8.0])) }],
                     note: "KNOWN_ISSUES 'Hands leave the camera's view': a pinch made in view, carried out of the picture and back, still held."))

        add(Scenario(name: "pinch_hidden_behind_hand", duration: 6,
                     hands: [HandScript(id: 0, isRight: true) { t in pose(0.05, 0, gap: Ramp.gap(t, [0.8...2.0])) },
                             HandScript(id: 1, isRight: false) { t in pose(-0.08, 0, depth: 0.40) }],
                     blind: { t in t >= 1.8 && t < 4.0 ? [0] : [] },
                     note: "The 2 s overlap hold: a hand missed beside the other is kept where it was, pinch included, after its pinch has ended."))

        add(Scenario(name: "close_to_lens", duration: 6,
                     hands: [HandScript(id: 0, isRight: true) { t in
                         pose(0, depth: 0.30 - 0.12 * sinf(Float(t) / 6 * .pi), gap: Ramp.gap(t, [1...2.5, 3.5...5])) }],
                     note: "KNOWN_ISSUES 'Hands very close to the camera': 18-30 cm."))

        add(Scenario(name: "two_hand_cross", duration: 5,
                     hands: [HandScript(id: 0, isRight: true) { t in pose(-0.2 + 0.4 * Ramp.smooth(t, 0.5, 4.5), 0.03) },
                             HandScript(id: 1, isRight: false) { t in pose(0.2 - 0.4 * Ramp.smooth(t, 0.5, 4.5), -0.03, depth: 0.47) }],
                     note: "KNOWN_ISSUES 'two hands together': hands crossing at nearly one depth, slot swaps."))

        add(Scenario(name: "clasp_overlap", duration: 6,
                     hands: [HandScript(id: 0, isRight: true) { t in pose(0.06, 0, gap: Ramp.gap(t, [0.8...2.6])) },
                             HandScript(id: 1, isRight: false) { t in
                                 pose(-0.3 + 0.37 * (Ramp.smooth(t, 0.8, 1.8) - Ramp.smooth(t, 3.4, 4.6)), 0.0, depth: 0.40) }],
                     note: "KNOWN_ISSUES 'two hands together' and the 2 s overlap hold: the pinched hand passes behind the other and comes back; the pinch may be lost or swapped (see pinch_hidden_behind_hand for the latch)."))

        add(Scenario(name: "two_hands_sweep", duration: 6,
                     hands: [HandScript(id: 0, isRight: true) { t in pose(0.16 + 0.12 * sinf(Float(t) * 2 * .pi * 0.9), 0.02, gap: Ramp.gap(t, [1.5...3.0])) },
                             HandScript(id: 1, isRight: false) { t in pose(-0.16 - 0.12 * sinf(Float(t) * 2 * .pi * 0.9 + 0.7), -0.02, depth: 0.47) }],
                     note: "Two hands moving side by side, never touching: no slot swaps, so the output's lag is measured for two slots (the clasp rows carry none, because their hands swap slots)."))

        add(Scenario(name: "edge_on_false_pinch", duration: 5,
                     hands: [HandScript(id: 0, isRight: true) { t in
                         pose(0, yaw: 1.4 * Ramp.smooth(t, 0.5, 2.5), gap: 0.045, curl: 0.15) }],
                     note: "KNOWN_ISSUES edge-on palm: tips 4.5 cm apart along the camera's axis project together.", webxr: true))

        add(Scenario(name: "edge_on_pitch", duration: 5,
                     hands: [HandScript(id: 0, isRight: true) { t in
                         pose(0, gap: 0.05, curl: 0.15, pitch: 1.35 * Ramp.smooth(t, 0.5, 2.5), tipDepth: 0.02) }],
                     note: "The fingers pointing at the camera (pitch): the palm foreshortens to a line, the tips project together. The solver's openness guard should fire here.", webxr: true))

        add(Scenario(name: "pinch_with_depth_offset", duration: 8,
                     hands: [HandScript(id: 0, isRight: true) { t in
                         pose(0.05, 0.02, gap: Ramp.gap(t, [1...3, 4.5...6.5]), pitch: 0.5, tipDepth: Ramp.gap(t, [1...3, 4.5...6.5]) > 0.02 ? 0.04 : 0.0) }],
                     note: "Real pinches: the tips meet with a depth offset, the hand pitched toward the camera, not in the image plane."))

        add(Scenario(name: "slow_hesitant_pinch", duration: 8,
                     hands: [HandScript(id: 0, isRight: true) { t in
                         let g: Float = t < 3 ? 0.07 - 0.045 * Ramp.smooth(t, 1, 2.5) : (t < 5.5 ? 0.025 - 0.02 * Ramp.smooth(t, 3, 3.8) : 0.005 + 0.065 * Ramp.smooth(t, 5.5, 7))
                         return pose(0.0, gap: g) }],
                     note: "A slow close that dwells at 2.5 cm before touching: the thresholds' own territory, where pinch v2 would change things.", webxr: true))

        add(Scenario(name: "c_shape_false_pinch", duration: 4,
                     hands: [HandScript(id: 0, isRight: true) { t in
                         pose(0, yaw: 0.95 * Ramp.smooth(t, 0.3, 1.3), gap: 0.025, curl: 0.5, indexCurl: 0.6, tipDepth: 0.03 * Ramp.smooth(t, 0.3, 1.3)) }],
                     note: "A C-shaped hand turned so its tips cross in the image (owner, 2026-11-06).", webxr: true))

        add(Scenario(name: "hide_and_return", duration: 5,
                     hands: [HandScript(id: 0, isRight: true) { t in pose(0, gap: Ramp.gap(t, [1.0...2.2])) }],
                     blind: { t in t >= 2.0 && t < 3.5 ? [0] : [] },
                     note: "A pinch released while the hand is missed, the hand back open 1.3 s later."))

        add(Scenario(name: "distance_sweep", duration: 8,
                     hands: [HandScript(id: 0, isRight: true) { t in
                         pose(0, depth: 0.2 + 0.65 * sinf(Float(t) / 8 * .pi), gap: Ramp.gap(t, [1...2, 3...4, 5...6])) }],
                     note: "0.2 to 0.85 m and back: error and pinches against distance, and the 0.8 m acquisition limit."))

        add(Scenario(name: "static_hold", duration: 8,
                     hands: [HandScript(id: 0, isRight: true) { t in pose(0.05, 0.02, gap: Ramp.gap(t, [3...6])) }],
                     note: "A still hand, open then pinched: output jitter.", webxr: true))

        add(Scenario(name: "head_motion", duration: 7,
                     hands: [HandScript(id: 0, isRight: true) { t in pose(0.05, 0, depth: 0.5, gap: Ramp.gap(t, [1...3, 4...6])) }],
                     camera: { t in
                         let yaw = 0.35 * sinf(Float(t) * 3.14), sway = 0.05 * sinf(Float(t) * 2.2)
                         var m = simd_float4x4(simd_quatf(angle: yaw, axis: SIMD3(0, 1, 0)))
                         m.columns.3 = SIMD4(sway, 0, 0, 1)
                         return m },
                     note: "The head turning and swaying: a hand held still in the world."))
        return list
    }()
}
