import Foundation
import simd
import AfterglowTrackingCore

/// A hand in the world for one frame, with who it is.
public struct SimHand: Sendable {
    public var id: Int
    public var isRight: Bool
    public var joints: [SIMD3<Float>]
    public init(id: Int, isRight: Bool, joints: [SIMD3<Float>]) { self.id = id; self.isRight = isRight; self.joints = joints }
}

/// How the sim imitates Apple's Vision hand pose: "optimistic detector v0". Every number is a first
/// guess from the repo's own logs and KNOWN_ISSUES (2026-12-16) and is NOT fitted to real traces; the
/// plan's fidelity gate (M1b) replaces them with fitted values or demotes the sim to a direction-only
/// check. Names say what each one stands for. What it leaves out is listed in docs/plans/hand-tracking.md.
public struct DetectorNoise: Sendable {
    /// Landmark jitter, pixels (1 sigma): per joint, and the fingertips, which are worse.
    public var jointSigmaPx: Float = 1.2
    public var tipSigmaPx: Float = 2.5
    /// A shift of the whole hand shared by its joints, smooth in time (AR(1)): real jitter is not independent per joint.
    public var commonSigmaPx: Float = 1.5
    public var commonRho: Float = 0.9
    /// A hand is missed for a run of results: chance per result of starting a miss, and of ending one.
    public var dropoutStart: Float = 0.015
    public var dropoutEnd: Float = 0.45
    /// Chirality comes back wrong in bursts: chance per result of a burst starting, and of it ending.
    public var chiralityFlipStart: Float = 0.01
    public var chiralityFlipEnd: Float = 0.3
    /// A tip hidden by the other (a real pinch): reported with this confidence, at this extra jitter.
    /// (This is the rule the solver was written against, from its 2026-11-08 log, so it agrees by construction.)
    public var hiddenTipConfidence: Float = 0.1
    public var hiddenTipSigmaPx: Float = 8
    /// Tips closer than this (metres) hide one of them.
    public var hideTipsUnder: Float = 0.012
    /// Two hands come back as one observation (the nearer) when their palms' centres are closer in the
    /// image than this many palm spans; negative turns it off.
    public var mergePalmSpans: Float = 1.0
    /// Joints outside the image: Vision guesses them with this confidence; more than this many
    /// outside, or the wrist outside, and the hand is not found.
    public var outsideConfidence: Float = 0.1
    public var maxOutsideJoints = 4
    /// Share of results listed in the other order, since Vision's order is arbitrary.
    public var shuffle: Float = 0.3
    /// From the image's capture to its result reaching the solver, seconds, with a frame of jitter.
    public var delaySeconds: Double = 0.08
    /// Depth map error, metres (1 sigma), and its age in render frames.
    public var depthSigma: Float = 0.006
    public var depthAgeFrames = 2
    public init() {}

    /// No noise at all: the rig's own geometry through the solver, for correctness tests.
    public static var perfect: DetectorNoise {
        var n = DetectorNoise()
        n.jointSigmaPx = 0; n.tipSigmaPx = 0; n.commonSigmaPx = 0; n.dropoutStart = 0; n.chiralityFlipStart = 0
        n.hideTipsUnder = 0; n.mergePalmSpans = -1; n.shuffle = 0; n.hiddenTipSigmaPx = 0
        n.delaySeconds = 0; n.depthSigma = 0; n.depthAgeFrames = 0; n.maxOutsideJoints = 6
        return n
    }
}

/// The imitation of Vision: the visible hands of a frame in, `RawHand`s out, in a random order.
/// Random draws are made in a fixed order for every hand in the scene each frame, whether or not it
/// is visible, so a scenario's random stream does not depend on which hands are in view.
public struct DetectorModel {
    public var noise: DetectorNoise
    public var camera: SimCamera
    private var rng: SeededRNG
    private var missing: [Int: Bool] = [:]
    private var flipping: [Int: Bool] = [:]
    private var common: [Int: SIMD2<Float>] = [:]

    public init(noise: DetectorNoise, camera: SimCamera = SimCamera(), seed: UInt64) {
        self.noise = noise
        self.camera = camera
        rng = SeededRNG(seed: seed)
    }

    /// `blind` are hand ids a scenario forces to be missed this frame (an occluder, a closed fist).
    public mutating func detect(_ hands: [SimHand], cameraToWorld: simd_float4x4, blind: Set<Int> = []) -> [RawHand] {
        struct Found { var id: Int; var raw: RawHand; var palmCentre: SIMD2<Float>; var palmSpan: Float; var depth: Float }
        var found: [Found] = []
        for hand in hands.sorted(by: { $0.id < $1.id }) {
            let wasMissing = missing[hand.id] ?? false
            let nowMissing = wasMissing ? !rng.chance(noise.dropoutEnd) : rng.chance(noise.dropoutStart)
            missing[hand.id] = nowMissing
            let wasFlipping = flipping[hand.id] ?? false
            let nowFlipping = wasFlipping ? !rng.chance(noise.chiralityFlipEnd) : rng.chance(noise.chiralityFlipStart)
            flipping[hand.id] = nowFlipping
            let previous = common[hand.id] ?? .zero
            let shift = previous * noise.commonRho
                + SIMD2(rng.gaussian(), rng.gaussian()) * noise.commonSigmaPx * (1 - noise.commonRho * noise.commonRho).squareRoot()
            common[hand.id] = shift
            let hideWhich = rng.chance(0.5) ? 8 : 4
            if nowMissing || blind.contains(hand.id) { continue }
            var pixels: [SIMD2<Float>] = []
            var outside = 0
            for j in hand.joints {
                guard let px = camera.project(j, cameraToWorld: cameraToWorld) else { outside = 99; break }
                pixels.append(px)
                if !camera.contains(px) { outside += 1 }
            }
            guard pixels.count == 21, outside <= noise.maxOutsideJoints, camera.contains(pixels[0]) else { continue }
            let truePixels = pixels
            let hidden = HandRig.tipDistance(hand.joints) < noise.hideTipsUnder ? hideWhich : -1
            var confidences = [Float](repeating: 0, count: 21)
            for i in 0..<21 {
                let sigma = (i == 4 || i == 8) ? noise.tipSigmaPx : noise.jointSigmaPx
                var p = pixels[i] + shift
                var confidence = 0.85 + 0.1 * rng.unit()
                if i == hidden {
                    p += SIMD2(rng.gaussian(), rng.gaussian()) * noise.hiddenTipSigmaPx
                    confidence = noise.hiddenTipConfidence
                } else {
                    p += SIMD2(rng.gaussian(), rng.gaussian()) * sigma
                }
                if !camera.contains(truePixels[i]) {
                    p.x = min(max(p.x, 0), Float(camera.width - 1)); p.y = min(max(p.y, 0), Float(camera.height - 1))
                    confidence = noise.outsideConfidence
                }
                pixels[i] = p
                confidences[i] = confidence
            }
            var chirality: RawHand.Chirality = hand.isRight ? .right : .left
            if nowFlipping { chirality = hand.isRight ? .left : .right }
            let palm = [0, 5, 9, 13, 17]
            let centre = palm.reduce(SIMD2<Float>.zero) { $0 + truePixels[$1] } / 5
            var span: Float = 0, pairs = 0
            for x in 0..<palm.count { for y in (x + 1)..<palm.count { span += simd_distance(truePixels[palm[x]], truePixels[palm[y]]); pairs += 1 } }
            found.append(Found(id: hand.id, raw: RawHand(landmarks: pixels, confidences: confidences, confidence: 0.9, chirality: chirality),
                               palmCentre: centre, palmSpan: span / Float(pairs), depth: camera.depth(hand.joints[0], cameraToWorld: cameraToWorld)))
        }
        // Hands whose palms sit on each other in the image come back as one observation: the nearer.
        if found.count == 2, noise.mergePalmSpans >= 0 {
            let d = simd_distance(found[0].palmCentre, found[1].palmCentre)
            if d < noise.mergePalmSpans * max(found[0].palmSpan, found[1].palmSpan) {
                found = [found[0].depth <= found[1].depth ? found[0] : found[1]]
            }
        }
        var raws = found.map(\.raw)
        if raws.count == 2 && rng.chance(noise.shuffle) { raws.swapAt(0, 1) }
        return raws
    }
}

/// Scene depth from the ground truth: each hand's palm depth over its image box, the background
/// elsewhere (the phone's real depth map is 256x192 and rough; this one is clean).
public struct SimDepth: DepthGrid {
    public var entries: [(min: SIMD2<Float>, max: SIMD2<Float>, depth: Float)]
    public var size: SIMD2<Float>
    public var summary: String { "simulated" }
    public func nearestDepth(at uv: SIMD2<Float>) -> Float? { sample(uv) }
    public func medianDepth(at uv: SIMD2<Float>) -> Float? { sample(uv) }
    private func sample(_ uv: SIMD2<Float>) -> Float? {
        let p = uv * size
        var best: Float?
        for e in entries where p.x >= e.min.x && p.x <= e.max.x && p.y >= e.min.y && p.y <= e.max.y {
            best = min(best ?? .infinity, e.depth - 0.01)
        }
        return best ?? 1.5
    }
}
