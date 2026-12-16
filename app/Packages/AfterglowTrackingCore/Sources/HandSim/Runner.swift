import Foundation
import simd
import AfterglowTrackingCore

public struct RunConfig: Sendable {
    public var seed: UInt64
    public var lidar = false
    public var webxr = false
    /// The subject's hand against the template (palm about 6 cm at 1.0): the solver assumes 5.5 cm.
    public var subjectScale: Float = 1
    public var detectorHz = 20
    public var noise = DetectorNoise()
    public init(seed: UInt64) { self.seed = seed }
}

/// One simulated frame: the truth and what the solver said.
public struct Frame: Sendable {
    public struct Truth: Sendable {
        public var id: Int
        public var isRight: Bool
        public var joints: [SIMD3<Float>]
        /// The wrist is inside the image, so a detector could see the hand.
        public var inView: Bool
        public var pinched: Bool
        public var depth: Float
    }
    public var time: Double
    public var truth: [Truth]
    public var output: [(slot: Int, state: TrackedHandState)]
}

public enum Runner {
    static let renderHz = 60
    /// Timestamps start high, as ARKit's do (seconds since boot).
    static let epoch = 5000.0
    /// The truth's pinch is contact, by a person's meaning and not the solver's constants (2.0 and 4.5 cm):
    /// the fingertips touch under 1.5 cm and have parted past 3 cm, with the band between as a hold.
    public static let truthCloseDistance: Float = 0.015, truthOpenDistance: Float = 0.03

    public static func run(_ scenario: Scenario, config: RunConfig) -> [Frame] {
        let camera = SimCamera()
        var detector = DetectorModel(noise: config.noise, camera: camera, seed: config.seed)
        var delayRNG = SeededRNG(seed: config.seed ^ 0xD1CE)
        var depthRNG = SeededRNG(seed: config.seed ^ 0xDEE7)
        let solver = HandSolver()
        if config.webxr { solver.pinchStartResults = 4 }
        let every = max(1, renderHz / config.detectorHz)
        let steps = Int(scenario.duration * Double(renderHz))
        let baseDelay = Int((config.noise.delaySeconds * Double(renderHz)).rounded())
        var frames: [Frame] = []
        var truthPinch: [Int: Bool] = [:]
        var pending: [(deliverAt: Int, raws: [RawHand], context: FrameContext)] = []
        var lastDeliver = 0
        var depthHistory: [[(min: SIMD2<Float>, max: SIMD2<Float>, depth: Float)]] = []
        frames.reserveCapacity(steps)
        for k in 0..<steps {
            let t = Double(k) / Double(renderHz)
            let cameraToWorld = scenario.camera(t)
            var hands: [SimHand] = []
            var truth: [Frame.Truth] = []
            for script in scenario.hands {
                guard let pose = script.pose(t) else { continue }
                let joints = HandRig.joints(pose, isRight: script.isRight, scale: script.scale * config.subjectScale)
                hands.append(SimHand(id: script.id, isRight: script.isRight, joints: joints))
                let wrist = camera.project(joints[0], cameraToWorld: cameraToWorld)
                let tips = HandRig.tipDistance(joints)
                let was = truthPinch[script.id] ?? false
                let pinched = was ? tips <= truthOpenDistance : tips < truthCloseDistance
                truthPinch[script.id] = pinched
                truth.append(Frame.Truth(id: script.id, isRight: script.isRight, joints: joints,
                                         inView: wrist.map(camera.contains) ?? false, pinched: pinched,
                                         depth: camera.depth(joints[0], cameraToWorld: cameraToWorld)))
            }
            // The depth map of this frame, for the frames to come (it arrives a little old).
            depthHistory.append(hands.compactMap { hand -> (min: SIMD2<Float>, max: SIMD2<Float>, depth: Float)? in
                let px = hand.joints.compactMap { camera.project($0, cameraToWorld: cameraToWorld) }
                guard px.count == 21 else { return nil }
                let palm = [0, 5, 9, 13, 17].map { camera.depth(hand.joints[$0], cameraToWorld: cameraToWorld) }.reduce(0, +) / 5
                return (SIMD2(px.map(\.x).min()!, px.map(\.y).min()!), SIMD2(px.map(\.x).max()!, px.map(\.y).max()!), palm)
            })
            if k % every == 0 {
                let raws = detector.detect(hands, cameraToWorld: cameraToWorld, blind: scenario.blind(t))
                var depth: SimDepth?
                if config.lidar {
                    let old = depthHistory[max(0, k - config.noise.depthAgeFrames)]
                    let noise = depthRNG.gaussian() * config.noise.depthSigma
                    depth = SimDepth(entries: old.map { ($0.min, $0.max, $0.depth + noise) }, size: SIMD2(Float(camera.width), Float(camera.height)))
                }
                let context = FrameContext(timestamp: epoch + t, width: camera.width, height: camera.height,
                                           focalLength: camera.focal, principalPoint: camera.principal,
                                           cameraToWorld: cameraToWorld, depth: depth)
                let jitter = baseDelay > 0 ? Int(delayRNG.next() % 3) - 1 : 0
                let at = max(k + max(baseDelay + jitter, 0), lastDeliver)
                lastDeliver = at
                pending.append((at, raws, context))
            }
            while let first = pending.first, first.deliverAt <= k {
                solver.ingest(first.raws, frame: first.context, detectorMs: 5)
                pending.removeFirst()
            }
            frames.append(Frame(time: t, truth: truth, output: solver.handsWithSlots(at: epoch + t)))
        }
        return frames
    }
}
