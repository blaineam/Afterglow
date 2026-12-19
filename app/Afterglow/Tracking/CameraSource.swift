import ARKit
import Metal

/// Where the picture and the head pose come from: ARKit world tracking on the wide camera
/// (6DoF), or an AVFoundation session on the ultra-wide with the head's rotation from the motion
/// sensors (3DoF). The renderer and the hand tracker see the same things either way.
protocol CameraSource: AnyObject {
    /// The latest camera image, ready to draw, with the pose it was taken from.
    var latestFrame: CapturedFrame? { get }
    /// The hand tracker fed with every image, nil with hands off.
    var hands: HandTracker? { get }
    /// "wide" or "ultra-wide", for the status line.
    var cameraName: String { get }
    /// Positional tracking (6) or rotation only (3).
    var degreesOfFreedom: Int { get }
    /// The motion reader, for taps on the viewer.
    var predictor: PosePredictor { get }
    /// The camera's transform in the world predicted for `time`, from the latest pose.
    func predictedCameraTransform(at time: Double) -> simd_float4x4?
    func start()
    func stop()
    /// The surfaces and the floor, where this source finds any (ARKit's planes today); nil
    /// otherwise. Replaces the renderer's casts to ARController.
    var room: RoomModel? { get }
    /// Turns surface finding (a room scan) on or off, where the source has it.
    func setScanning(_ on: Bool)
    /// The source's own word for how well it tracks, as the hand-trace format writes it
    /// ("normal", "limited", "notAvailable").
    var trackingState: String { get }
}

/// One camera image as the hand tracker takes it, from either source.
struct HandImage {
    let pixelBuffer: CVPixelBuffer
    let timestamp: Double
    let intrinsics: simd_float3x3
    let width: Int
    let height: Int
    let cameraTransform: simd_float4x4
    let sceneDepth: ARDepthData?
    /// ARKit's tracking state as the hand-trace recorder writes it ("normal", "limited", "notAvailable"); the ultra-wide
    /// path has no tracking state and says "normal".
    var trackingState: String = "normal"
}
