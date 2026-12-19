// Landmark scenes. The head starts at the world origin; z is up.
// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation

public enum SceneKind: String, CaseIterable, Sendable {
    case room          // a furnished room: points on walls, floor, ceiling and a few furniture clusters
    case lowTexture    // blank walls with one small textured patch and a handful of stray points
    case near          // a desk at arm's length and little else
    case far           // a hall or outdoors: almost everything is 8 to 30 m away
}

/// The geometry behind the landmarks, for the image renderer: what the landmark draws were
/// placed on. Recording it draws nothing, so the landmarks are what they always were.
public struct SceneLayout: Sendable {
    public var lo = V3.zero, hi = V3.zero      // the room's box (world)
    public var eye = 0.0                        // eye height above the floor
    public var furniture: [V3] = []             // furniture centres (room)
    public var patch: (wallX: Double, cy: Double, cz: Double)? = nil   // the textured patch (low texture)
    public var strays: Range<Int> = 0..<0       // landmark indices of stray points drawn as small marks
}

public struct Scene: Sendable {
    public var kind: SceneKind
    public var landmarks: [V3]
    public var layout = SceneLayout()

    public static func make(_ kind: SceneKind, rng: inout SeededRNG) -> Scene {
        var pts: [V3] = []
        let eye = rng.uniform(1.1, 1.7)                      // seated to standing
        let hx = rng.uniform(2.2, 3.5), hy = rng.uniform(2.2, 3.5), top = rng.uniform(2.4, 2.9) - eye
        let lo = V3(-hx + rng.uniform(-0.5, 0.5), -hy + rng.uniform(-0.5, 0.5), -eye)
        let hi = V3(lo.x + 2 * hx, lo.y + 2 * hy, top)
        func onBox(_ rng: inout SeededRNG) -> V3 {
            let d = hi - lo
            let areas = [d.y * d.z, d.y * d.z, d.x * d.z, d.x * d.z, d.x * d.y, d.x * d.y]
            var pick = rng.uniform(0, areas.reduce(0, +)), face = 0
            while face < 5 && pick > areas[face] { pick -= areas[face]; face += 1 }
            var p = V3(rng.uniform(lo.x, hi.x), rng.uniform(lo.y, hi.y), rng.uniform(lo.z, hi.z))
            switch face { case 0: p.x = lo.x; case 1: p.x = hi.x; case 2: p.y = lo.y; case 3: p.y = hi.y; case 4: p.z = lo.z; default: p.z = hi.z }
            return p
        }
        var layout = SceneLayout(lo: lo, hi: hi, eye: eye)
        switch kind {
        case .room:
            for _ in 0..<520 { pts.append(onBox(&rng)) }
            for _ in 0..<4 {     // furniture
                let c = V3(rng.uniform(lo.x + 0.4, hi.x - 0.4), rng.uniform(lo.y + 0.4, hi.y - 0.4), lo.z + rng.uniform(0.3, 0.9))
                if length(V3(c.x, c.y, 0)) < 1.6 { continue }      // keep the walking space clear
                layout.furniture.append(c)
                for _ in 0..<40 { pts.append(c + rng.uniform3(0.35)) }
            }
        case .lowTexture:
            let wall = hi.x, cy = rng.uniform(-0.8, 0.8), cz = rng.uniform(-0.3, 0.5)
            layout.patch = (wall, cy, cz)
            for _ in 0..<22 { pts.append(V3(wall, cy + rng.uniform(-0.5, 0.5), cz + rng.uniform(-0.4, 0.4))) }
            layout.strays = pts.count..<(pts.count + 12)
            for _ in 0..<12 { pts.append(onBox(&rng)) }
        case .near:
            for _ in 0..<160 { pts.append(V3(rng.uniform(0.3, 0.9), rng.uniform(-0.6, 0.6), rng.uniform(-0.55, 0.1))) }
            for _ in 0..<40 { pts.append(onBox(&rng)) }
        case .far:
            for _ in 0..<320 {
                let az = rng.uniform(0, 2 * .pi), el = rng.uniform(-0.05, 0.9), r = rng.logUniform(8, 30)
                pts.append(V3(r * cos(el) * cos(az), r * cos(el) * sin(az), r * sin(el)))
            }
            for _ in 0..<120 {   // the ground
                let az = rng.uniform(0, 2 * .pi), r = rng.logUniform(3, 30)
                pts.append(V3(r * cos(az), r * sin(az), -eye))
            }
        }
        return Scene(kind: kind, landmarks: pts, layout: layout)
    }
}
