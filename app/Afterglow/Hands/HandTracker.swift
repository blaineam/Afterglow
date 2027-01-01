import ARKit
import Vision
import CoreImage
import simd
import AfterglowTrackingCore

/// Hands from Apple's Vision hand pose on the Neural Engine, the way the Unity app's `HandTracker`
/// does it on the iPhone: each camera image goes to `VNDetectHumanHandPoseRequest` (up to two
/// hands, 21 joints each, a confidence per joint and which hand it is), at most `handHz` images a
/// second (`ImageCadence`) and one at a time, so no work queues up that cannot be used. Each result's landmarks are
/// placed in 3D by `HandGeometry` as a flat hand at the learned palm size; where the phone has
/// LiDAR the scene depth at the palm teaches that size (25-70 cm, within the fit's trust). The
/// joints are smoothed with One Euro filters, held for 0.6 s through a missed image, and moved on
/// by the palm's speed for the time since their image. A pinch is the thumb and index tips within
/// 2 cm (open again past 4.5 cm; the image distance over the knuckles' width), held 0.1 s to start or end, never started with a
/// tip at the image's edge or a hand turned edge-on. Logs [Hands] and [Pinch].
final class HandTracker: @unchecked Sendable {
    private let solver: HandSolver
    private let queue = DispatchQueue(label: "afterglow.hands", qos: .userInteractive)
    private let request: VNDetectHumanHandPoseRequest
    private let lock = NSLock()
    private var busy = false
    /// Which images go to Vision; under `lock`.
    private var cadence: ImageCadence
    /// The latest time the hands were drawn for (`hands(at:)`), so the next result eases away from what was on the screen; under `lock`.
    private var shownAt: Double = 0
    /// Images a second, changeable while running (the renderer sets it every frame).
    var hertz: Int {
        get { lock.lock(); defer { lock.unlock() }; return cadence.hertz }
        set { lock.lock(); defer { lock.unlock() }; cadence.hertz = newValue }
    }
    private let useDepth: Bool
    private var ciContext: CIContext?
    private var useCIImage = false

    /// The hand-trace recorder while one is running (Settings > Record hand traces, or the launch option `TRACKREC`), else nil.
    /// Set from the main actor, read on the hands queue under `lock`.
    /// Attaching a recorder resets the solver (it starts from nothing, as a replay does), so a recording's file replays exactly: the live
    /// solver otherwise carries a learned palm size, filters and slots that the file does not hold.
    var recorder: HandRecorder? {
        get { lock.lock(); defer { lock.unlock() }; return recorderStorage }
        set {
            lock.lock(); defer { lock.unlock() }
            if newValue != nil, recorderStorage !== newValue { solver.reset() }
            recorderStorage = newValue
        }
    }
    private var recorderStorage: HandRecorder?

    /// Results in a row a pinch needs to start; three, four in a WebXR session.
    var pinchStartResults: Int {
        get { lock.lock(); defer { lock.unlock() }; return solver.pinchStartResults }
        set { lock.lock(); defer { lock.unlock() }; solver.pinchStartResults = newValue }
    }

    private static let jointOrder: [VNHumanHandPoseObservation.JointName] = [
        .wrist, .thumbCMC, .thumbMP, .thumbIP, .thumbTip,
        .indexMCP, .indexPIP, .indexDIP, .indexTip,
        .middleMCP, .middlePIP, .middleDIP, .middleTip,
        .ringMCP, .ringPIP, .ringDIP, .ringTip,
        .littleMCP, .littlePIP, .littleDIP, .littleTip,
    ]

    init(hertz: Int, useDepth: Bool) {
        cadence = ImageCadence(hertz: hertz)
        self.useDepth = useDepth
        solver = HandSolver(log: { log($0) })
        request = VNDetectHumanHandPoseRequest()
        request.maximumHandCount = 2
        log("[Hands] Vision hand pose on the Neural Engine finds the hands, up to \(hertz) images/s; a flat hand from its landmarks places each hand at the learned palm size\(useDepth ? ", taught by the scene depth" : "")")
    }

    /// The hands as of `time`: the latest results moved on by their speed.
    func hands(at time: Double) -> [TrackedHandState] {
        lock.lock()
        defer { lock.unlock() }
        shownAt = time
        return solver.hands(at: time)
    }

    /// Offers a camera frame. Taken when the last request is done and `handHz` allows; refused
    /// otherwise, so the AR delegate never waits.
    func submit(_ frame: HandImage) {
        lock.lock()
        guard cadence.takes(imageAt: frame.timestamp, free: !busy) else {
            lock.unlock()
            return
        }
        busy = true
        lock.unlock()
        let boxed = Unchecked(frame)
        queue.async { [self] in
            process(boxed.value)
            lock.lock()
            busy = false
            lock.unlock()
        }
    }

    private func process(_ frame: HandImage) {
        let started = CACurrentMediaTime()
        let width = frame.width
        let height = frame.height
        var observations: [VNHumanHandPoseObservation] = []
        do {
            if !useCIImage {
                let handler = VNImageRequestHandler(cvPixelBuffer: frame.pixelBuffer, orientation: .up, options: [:])
                try handler.perform([request])
            } else {
                try performThroughCoreImage(frame)
            }
            observations = request.results ?? []
        } catch {
            if !useCIImage {
                // A pixel format Vision will not take directly (the phone's 10-bit buffers, if so):
                // give it the image through Core Image instead.
                useCIImage = true
                log("[Hands] Vision refused the camera buffer (\(error.localizedDescription)); converting through Core Image")
                do {
                    try performThroughCoreImage(frame)
                    observations = request.results ?? []
                } catch {
                    log("[Hands] Vision failed: \(error.localizedDescription)")
                }
            } else {
                log("[Hands] Vision failed: \(error.localizedDescription)")
            }
        }
        let ms = (CACurrentMediaTime() - started) * 1000

        // Each observation as image pixels, MediaPipe order, x right and y down.
        var seen: [RawHand] = []
        for observation in observations where observation.confidence >= HandSolver.minHandConfidence {
            guard let points = try? observation.recognizedPoints(.all) else { continue }
            var landmarks: [SIMD2<Float>] = []
            var confidences: [Float] = []
            for name in Self.jointOrder {
                let p = points[name]
                landmarks.append(SIMD2(Float(p?.location.x ?? 0) * Float(width), (1 - Float(p?.location.y ?? 0)) * Float(height)))
                confidences.append(p?.confidence ?? 0)
            }
            let chirality: RawHand.Chirality = observation.chirality == .right ? .right : observation.chirality == .left ? .left : .unknown
            seen.append(RawHand(landmarks: landmarks, confidences: confidences, confidence: observation.confidence, chirality: chirality))
        }

        let k = frame.intrinsics
        let context = FrameContext(timestamp: frame.timestamp, width: width, height: height,
                                   focalLength: SIMD2(k.columns.0.x, k.columns.1.y), principalPoint: SIMD2(k.columns.2.x, k.columns.2.y),
                                   cameraToWorld: frame.cameraTransform,
                                   depth: useDepth ? frame.sceneDepth.map { ARDepthGrid(sceneDepth: $0) } : nil)
        // The solver and its output under the lock; the recorder's work (quantizing the landmarks and handing the result to its own
        // queue) after it is released, so the render thread, which reads the hands under the same lock every frame, never waits on it.
        var tap: (() -> Void)?
        lock.lock()
        if let recorder = recorderStorage {
            // Recording: the solver is given what the file will hold (rounded to its fixed-point numbers, with the depth it is asked logged),
            // so the file replays as exactly what the solver did, and the recorder gets the result and the output read at its arrival.
            // Landmarks and numbers only: the pixel buffer never leaves this method.
            let given = recorder.solverInput(seen, frame: context)
            let arrival = recorder.arrivalTime()
            let shown = TraceInput.time(lastShown(arrival: arrival))
            solver.ingest(given.seen, frame: given.frame, detectorMs: ms, shownAt: shown)
            let fused = solver.handsWithSlots(at: arrival)
            let state = frame.trackingState
            tap = { recorder.tap(seen: given.seen, frame: given.frame, arrival: arrival, fused: fused, trackingState: state, shownAt: shown) }
        } else {
            solver.ingest(seen, frame: context, detectorMs: ms, shownAt: lastShown(arrival: CACurrentMediaTime()))
        }
        lock.unlock()
        tap?()
    }

    /// The time the hands on the screen were drawn for, as a result arrives: the newest frame's, which is its display time and so a little
    /// ahead of the arrival; the arrival when nothing has drawn them lately. Called under `lock`.
    private func lastShown(arrival: Double) -> Double { min(max(shownAt, arrival), arrival + 0.1) }

    private func performThroughCoreImage(_ frame: HandImage) throws {
        if ciContext == nil { ciContext = CIContext(options: [.useSoftwareRenderer: false]) }
        let image = CIImage(cvPixelBuffer: frame.pixelBuffer)
        let handler = VNImageRequestHandler(ciImage: image, orientation: .up, options: [:])
        try handler.perform([request])
    }

    /// The nearest confident scene depth in a 3x3 window at a fraction of the way across and down
    /// the image; nil when none.
    fileprivate static func nearestDepth(_ sceneDepth: ARDepthData, at uv: SIMD2<Float>) -> Float? {
        let map = sceneDepth.depthMap
        guard CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_DepthFloat32 else { return nil }
        let width = CVPixelBufferGetWidth(map), height = CVPixelBufferGetHeight(map)
        guard uv.x >= 0, uv.x < 1, uv.y >= 0, uv.y < 1 else { return nil }
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(map)
        var confidenceBase: UnsafeMutableRawPointer?
        var confidenceRow = 0
        if let confidence = sceneDepth.confidenceMap {
            CVPixelBufferLockBaseAddress(confidence, .readOnly)
            confidenceBase = CVPixelBufferGetBaseAddress(confidence)
            confidenceRow = CVPixelBufferGetBytesPerRow(confidence)
        }
        defer { if let confidence = sceneDepth.confidenceMap { CVPixelBufferUnlockBaseAddress(confidence, .readOnly) } }
        let cx = Int(uv.x * Float(width)), cy = Int(uv.y * Float(height))
        var nearest: Float?
        for y in max(0, cy - 1)...min(height - 1, cy + 1) {
            for x in max(0, cx - 1)...min(width - 1, cx + 1) {
                let d = base.load(fromByteOffset: y * rowBytes + x * 4, as: Float.self)
                guard d > 0.1, d.isFinite else { continue }
                if let confidenceBase, confidenceBase.load(fromByteOffset: y * confidenceRow + x, as: UInt8.self) < 1 { continue }
                if nearest == nil || d < nearest! { nearest = d }
            }
        }
        return nearest
    }

    /// The median scene depth in a 5x5 window at a fraction of the way across and down the image,
    /// of samples with at least medium confidence; nil when none.
    fileprivate static func sampleDepth(_ sceneDepth: ARDepthData, at uv: SIMD2<Float>, radius: Int = 2) -> Float? {
        let map = sceneDepth.depthMap
        guard CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_DepthFloat32 else { return nil }
        let width = CVPixelBufferGetWidth(map), height = CVPixelBufferGetHeight(map)
        guard uv.x >= 0, uv.x < 1, uv.y >= 0, uv.y < 1 else { return nil }
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(map)
        var confidenceBase: UnsafeMutableRawPointer?
        var confidenceRow = 0
        if let confidence = sceneDepth.confidenceMap {
            CVPixelBufferLockBaseAddress(confidence, .readOnly)
            confidenceBase = CVPixelBufferGetBaseAddress(confidence)
            confidenceRow = CVPixelBufferGetBytesPerRow(confidence)
        }
        defer { if let confidence = sceneDepth.confidenceMap { CVPixelBufferUnlockBaseAddress(confidence, .readOnly) } }
        let cx = Int(uv.x * Float(width)), cy = Int(uv.y * Float(height))
        var samples: [Float] = []
        for y in max(0, cy - radius)...min(height - 1, cy + radius) {
            for x in max(0, cx - radius)...min(width - 1, cx + radius) {
                let d = base.load(fromByteOffset: y * rowBytes + x * 4, as: Float.self)
                guard d > 0, d.isFinite else { continue }
                if let confidenceBase, confidenceBase.load(fromByteOffset: y * confidenceRow + x, as: UInt8.self) < 1 { continue }
                samples.append(d)
            }
        }
        guard !samples.isEmpty else { return nil }
        samples.sort()
        return samples[samples.count / 2]
    }
}

/// ARKit's scene depth for the solver.
private struct ARDepthGrid: DepthGrid {
    let sceneDepth: ARDepthData
    func nearestDepth(at uv: SIMD2<Float>) -> Float? { HandTracker.nearestDepth(sceneDepth, at: uv) }
    func medianDepth(at uv: SIMD2<Float>) -> Float? { HandTracker.sampleDepth(sceneDepth, at: uv) }
    var summary: String {
        "\(CVPixelBufferGetWidth(sceneDepth.depthMap))x\(CVPixelBufferGetHeight(sceneDepth.depthMap)), \(sceneDepth.confidenceMap != nil ? "with" : "without") confidence"
    }
}

/// Carries a non-Sendable value across a queue hop that the caller knows is safe (one frame handed
/// to one worker at a time).
final class Unchecked<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
