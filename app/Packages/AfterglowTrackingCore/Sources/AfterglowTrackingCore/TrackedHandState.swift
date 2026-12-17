import simd

/// One hand as the app sees it, for drawing and interaction: its joints in the world, whether it is
/// pinching, and where.
public struct TrackedHandState: Sendable {
    public var joints: [SIMD3<Float>]         // 21, world space, metres
    public var pinched: Bool
    public var pinchPoint: SIMD3<Float>       // between the thumb and index tips
    public var handedness: Float              // 0 left .. 1 right, blended over results
    public var confidence: Float
    public var distance: Float                // the palm from the camera, metres
    public var isRight: Bool { handedness >= 0.5 }

    public init(joints: [SIMD3<Float>], pinched: Bool, pinchPoint: SIMD3<Float>, handedness: Float, confidence: Float, distance: Float) {
        self.joints = joints
        self.pinched = pinched
        self.pinchPoint = pinchPoint
        self.handedness = handedness
        self.confidence = confidence
        self.distance = distance
    }
}
