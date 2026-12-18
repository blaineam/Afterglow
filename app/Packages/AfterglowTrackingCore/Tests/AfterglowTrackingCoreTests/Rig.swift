import simd
@testable import AfterglowTrackingCore

/// A tiny deterministic rig for the solver's tests: a flat hand drawn in image pixels (index finger
/// on the left, fingers up, wrist below), in a 1920x1440 image with a 1384 px focal length and an
/// identity camera pose. At scale 2 the palm's span is about 167 px, which the default palm size
/// (5.5 cm) places 0.455 m from the camera; 1 cm there is about 30 px.
enum Rig {
    static let width = 1920, height = 1440
    static let focal = SIMD2<Float>(1384, 1384)
    static let principal = SIMD2<Float>(960, 720)
    static let pxPerCm: Float = 30.4

    /// Landmarks in MediaPipe order. `tipGapPx` is the thumb tip's distance left of the index tip.
    static func hand(at centre: SIMD2<Float> = SIMD2(960, 720), scale: Float = 2, tipGapPx: Float = 200,
                     chirality: RawHand.Chirality = .right, confidence: Float = 0.9,
                     tipConfidences: (thumb: Float, index: Float)? = nil, wristOffsetUnits: SIMD2<Float> = SIMD2(0, 130)) -> RawHand {
        var u = [SIMD2<Float>](repeating: .zero, count: 21)
        u[0] = wristOffsetUnits
        let xs: [Float] = [-45, -15, 15, 45]
        for (f, base) in [5, 9, 13, 17].enumerated() {
            u[base] = SIMD2(xs[f], 0)
            u[base + 1] = SIMD2(xs[f], -35)
            u[base + 2] = SIMD2(xs[f], -60)
            u[base + 3] = SIMD2(xs[f], -80)
        }
        u[1] = SIMD2(-60, 100); u[2] = SIMD2(-80, 70); u[3] = SIMD2(-90, 40)
        var px = u.map { centre + $0 * scale }
        px[4] = px[8] + SIMD2(-tipGapPx, 0)
        var c = [Float](repeating: confidence, count: 21)
        if let t = tipConfidences { c[4] = t.thumb; c[8] = t.index }
        return RawHand(landmarks: px, confidences: c, confidence: confidence, chirality: chirality)
    }

    static func frame(_ t: Double, depth: DepthGrid? = nil, pose: simd_float4x4 = matrix_identity_float4x4) -> FrameContext {
        FrameContext(timestamp: t, width: width, height: height, focalLength: focal, principalPoint: principal, cameraToWorld: pose, depth: depth)
    }

    /// Feeds hands at 20 Hz starting at `from` for `count` results; returns the time after the last.
    @discardableResult
    static func feed(_ solver: HandSolver, _ hands: @autoclosure () -> [RawHand], count: Int, from t: Double = 1, hz: Double = 20) -> Double {
        var now = t
        for _ in 0..<count {
            solver.ingest(hands(), frame: frame(now), detectorMs: 5)
            now += 1 / hz
        }
        return now
    }
}

/// A constant scene depth, for the depth-teaching paths.
struct FlatDepth: DepthGrid {
    var near: Float?
    var median: Float?
    var summary: String { "test" }
    func nearestDepth(at uv: SIMD2<Float>) -> Float? { near }
    func medianDepth(at uv: SIMD2<Float>) -> Float? { median }
}

/// A detector fed at a steady rate (20 Hz unless said), so the tests can say "results".
struct Clocked {
    var detector: PinchDetector
    var time = 100.0
    var step = 0.05
    init(closeDistance: Float = 0.02, openDistance: Float = 0.045, releaseResults: Int = 3, startResults: Int = 3, hz: Double = 20) {
        detector = PinchDetector(closeDistance: closeDistance, openDistance: openDistance, releaseResults: releaseResults, startResults: startResults)
        step = 1 / hz
    }
    var isPinched: Bool { detector.isPinched }
    @discardableResult
    mutating func update(tipDistance: Float, allowStart: Bool = true, tipsSure: Bool = true, startCounts: Bool = true) -> Bool {
        time += step
        return detector.update(tipDistance: tipDistance, time: time, allowStart: allowStart, tipsSure: tipsSure, startCounts: startCounts)
    }
    mutating func resume(tipDistance: Float) { detector.resume(tipDistance: tipDistance) }
}

