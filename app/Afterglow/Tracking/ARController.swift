import AfterglowPoseSeam
import AfterglowTrackingCore
import ARKit
import Metal
import CoreVideo

/// The latest camera frame, ready to draw: its pose and when it was taken, the intrinsics that
/// give its field of view, and its image as two Metal textures (luma and chroma planes) that stay
/// valid while this struct is held.
struct CapturedFrame: @unchecked Sendable {
    let pose: PoseSample
    let intrinsics: simd_float3x3
    let imageWidth: Int
    let imageHeight: Int
    let luma: MTLTexture
    let chroma: MTLTexture
    // The Metal textures are views of the pixel buffer's planes and stay valid only while these
    // cache entries are retained, so they travel with the frame.
    let lumaRef: CVMetalTexture
    let chromaRef: CVMetalTexture
    /// The LiDAR scene depth and confidence as textures, for occlusion; nil without.
    var depth: MTLTexture? = nil
    var depthConfidence: MTLTexture? = nil
    var depthRefs: [CVMetalTexture] = []
    // And the pixel buffer itself: ARKit recycles it for a new capture once its frame is released,
    // which showed as coloured static in passthrough (2026-11-06).
    let pixelBuffer: CVPixelBuffer
    /// Video range (Y 16-235, C 16-240 of 255) rather than full range; 10-bit buffers are video range.
    let videoRange: Bool
}

/// Runs ARKit world tracking: picks the camera format (the ultra-wide at 60 fps where the phone
/// offers it), hands each frame's pose to the predictor and its image to the renderer, and logs
/// tracking as the Unity app does under [AR], [Camera] and [Passthrough].
final class ARController: NSObject, ARSessionDelegate, CameraSource, @unchecked Sendable {
    let degreesOfFreedom = 6

    let session = ARSession()
    let predictor = PosePredictor()
    private let device: MTLDevice
    private let textures: CameraTextures
    private let queue = DispatchQueue(label: "afterglow.ar", qos: .userInteractive)
    private let lock = NSLock()
    private var latest: CapturedFrame?
    private var frameCount = 0
    private var framesSinceLog = 0
    private var lastLog: Double = 0
    private var lastState = ""
    private var loggedImage = false
    private let preferUltraWide: Bool
    private let wantsDepth: Bool
    /// The hand tracker fed with every frame; nil with hands off.
    let hands: HandTracker?
    /// Holds the hands back while ARKit starts; under `lock`.
    private var handStart = HandStartGate()
    /// The surfaces found.
    let roomModel = RoomModel()
    var room: RoomModel? { roomModel }
    /// ARKit's tracking state in the hand-trace format's words, from the latest frame.
    var trackingState: String {
        lock.lock()
        defer { lock.unlock() }
        return latestTrackingState
    }
    private var latestTrackingState = "notAvailable"
    /// Whether plane detection runs (a scan); it costs CPU, so only while wanted.
    private(set) var scanning = false
    private var lastFloorRay: TimeInterval = 0
    private(set) var chosenFormatText = "none"
    private(set) var cameraName = "wide"

    /// Read once a launch: how much of ARKit this phone's OS has let the app start.
    static let startGuard = ARStartGuard(defaults: .standard, system: ProcessInfo.processInfo.operatingSystemVersionString)
    /// How long frames must flow before a start counts as survived.
    private static let survivalSeconds: TimeInterval = 3
    // The session's queue only, once it runs.
    private var startUnproven = false
    private var firstFrameTime: TimeInterval?

    init(device: MTLDevice, preferUltraWide: Bool, hands: HandTracker?, wantsDepth: Bool) {
        self.device = device
        self.preferUltraWide = preferUltraWide
        self.hands = hands
        self.wantsDepth = wantsDepth
        textures = CameraTextures(device: device)
        super.init()
    }

    var latestFrame: CapturedFrame? {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    func start() {
        guard ARWorldTrackingConfiguration.isSupported else {
            log("[AR] World tracking is not supported on this device")
            return
        }
        let configuration = ARWorldTrackingConfiguration()
        configuration.planeDetection = planes(scanning: scanning)
        configuration.isLightEstimationEnabled = false
        configuration.environmentTexturing = .none
        configuration.worldAlignment = .gravity
        if let format = chooseFormat() {
            configuration.videoFormat = format
        }
        // The scene depth (LiDAR) teaches the hand tracker the user's palm size.
        if wantsDepth && hands != nil && ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            configuration.frameSemantics.insert(.sceneDepth)
            log("[AR] Scene depth on, for the hands' palm size")
        }
        session.delegate = self
        session.delegateQueue = queue
        // Without permission there are no frames to prove the start by.
        queue.sync {
            startUnproven = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
            firstFrameTime = nil
            if startUnproven { Self.startGuard.starting() }
        }
        lock.lock()
        handStart = HandStartGate()
        lock.unlock()
        session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
        predictor.start()
        log("[AR] World tracking started, format \(chosenFormatText), \(cameraName) camera")
    }

    // Level planes always, for the floor the games and the dock stand on; walls with the scan.
    // None where ARKit has aborted starting with them.
    private func planes(scanning: Bool) -> ARWorldTrackingConfiguration.PlaneDetection {
        if Self.startGuard.level >= .noPlanes {
            log("[AR] Plane detection off: ARKit did not survive starting on this OS")
            return []
        }
        return scanning ? [.horizontal, .vertical] : [.horizontal]
    }

    private func abandonStart() {
        if startUnproven { Self.startGuard.abandoned() }
        startUnproven = false
    }

    func stop() {
        queue.sync { abandonStart() }
        session.pause()
        predictor.stop()
        log("[AR] World tracking stopped")
    }

    /// Turns plane detection on or off; the session keeps tracking across the change.
    func setScanning(_ on: Bool) {
        guard on != scanning, let configuration = session.configuration as? ARWorldTrackingConfiguration else { scanning = on; return }
        scanning = on
        configuration.planeDetection = planes(scanning: on)
        session.run(configuration)
        log("[Room] Scan \(on ? "started" : "ended")")
    }

    func session(_ session: ARSession, didAdd anchors: [ARAnchor]) { roomModel.update(anchors) }
    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) { roomModel.update(anchors) }
    func session(_ session: ARSession, didRemove anchors: [ARAnchor]) { roomModel.remove(anchors) }

    func predictedCameraTransform(at time: Double) -> simd_float4x4? {
        guard let frame = latestFrame else { return nil }
        return predictor.predict(frame.pose, to: time)
    }

    // The format: the ultra-wide at 60 fps if the phone lists one (about 120 degrees across, so
    // the view is not magnified to fill the viewer), else the wide camera's 1920x1440 at 60.
    private func chooseFormat() -> ARConfiguration.VideoFormat? {
        let formats = ARWorldTrackingConfiguration.supportedVideoFormats
        var lines = ["[Camera] \(formats.count) world-tracking video formats:"]
        for (index, f) in formats.enumerated() {
            lines.append("  \(index): \(Int(f.imageResolution.width))x\(Int(f.imageResolution.height)) @\(f.framesPerSecond)fps \(Self.name(of: f.captureDeviceType))\(f.isVideoHDRSupported ? " hdr" : "")")
        }
        log(lines.joined(separator: "\n"))

        func best(_ type: AVCaptureDevice.DeviceType, maxWidth: CGFloat) -> ARConfiguration.VideoFormat? {
            formats.filter { $0.captureDeviceType == type && $0.framesPerSecond == 60 && $0.imageResolution.width <= maxWidth && !$0.isVideoHDRSupported }
                .max { $0.imageResolution.width < $1.imageResolution.width }
        }
        var chosen: ARConfiguration.VideoFormat?
        if preferUltraWide, let ultra = best(.builtInUltraWideCamera, maxWidth: 1920) {
            chosen = ultra
            cameraName = "ultra-wide"
        } else {
            if preferUltraWide {
                log("[Camera] No ultra-wide world-tracking format on this phone; using the wide camera")
            }
            chosen = best(.builtInWideAngleCamera, maxWidth: 1920) ?? formats.first { $0.framesPerSecond == 60 }
            cameraName = "wide"
        }
        if let chosen {
            chosenFormatText = "\(Int(chosen.imageResolution.width))x\(Int(chosen.imageResolution.height))@\(chosen.framesPerSecond)"
        }
        return chosen
    }

    private static func name(of type: AVCaptureDevice.DeviceType) -> String {
        switch type {
        case .builtInWideAngleCamera: return "wide"
        case .builtInUltraWideCamera: return "ultrawide"
        case .builtInTelephotoCamera: return "telephoto"
        default: return type.rawValue
        }
    }

    // MARK: ARSessionDelegate

    /// The names the hand-trace format uses for ARKit's tracking state.
    static func trackingName(_ state: ARCamera.TrackingState) -> String {
        switch state {
        case .normal: return "normal"
        case .notAvailable: return "notAvailable"
        case .limited: return "limited"
        }
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        if startUnproven {
            let first = firstFrameTime ?? frame.timestamp
            firstFrameTime = first
            if frame.timestamp - first >= Self.survivalSeconds {
                startUnproven = false
                Self.startGuard.survived()
            }
        }
        let pose = PoseSample(timestamp: frame.timestamp, transform: frame.camera.transform)
        predictor.arrived(pose)
        let trackingName = Self.trackingName(frame.camera.trackingState)
        lock.lock()
        latestTrackingState = trackingName
        let handsMayStart = handStart.admits(trackingNormal: trackingName == "normal", timestamp: frame.timestamp)
        lock.unlock()
        if handsMayStart {
            hands?.submit(HandImage(pixelBuffer: frame.capturedImage, timestamp: frame.timestamp, intrinsics: frame.camera.intrinsics,
                                    width: CVPixelBufferGetWidth(frame.capturedImage), height: CVPixelBufferGetHeight(frame.capturedImage),
                                    cameraTransform: frame.camera.transform, sceneDepth: frame.sceneDepth,
                                    trackingState: trackingName))
        }

        // The iPhone 18 Pro Max delivers x420, 10-bit video-range samples left-justified in 16-bit
        // words, even for its non-HDR formats; read as 8-bit it was coloured static (2026-11-06).
        // CameraTextures reads 10-bit planes as 16-bit unorm, which takes the 10 bits as a fraction.
        var captured = textures.frame(pose: pose, intrinsics: frame.camera.intrinsics, buffer: frame.capturedImage)
        if var c = captured, let sceneDepth = frame.sceneDepth,
           let d = textures.texture(from: sceneDepth.depthMap, plane: 0, format: .r32Float) {
            c.depth = d.texture
            c.depthRefs = [d.ref]
            if let confidenceMap = sceneDepth.confidenceMap, let cf = textures.texture(from: confidenceMap, plane: 0, format: .r8Uint) {
                c.depthConfidence = cf.texture
                c.depthRefs.append(cf.ref)
            }
            captured = c
        }
        roomModel.logStatus(now: frame.timestamp)
        // The floor, between planes: a ray straight down from the camera once a second.
        let cameraPosition = SIMD3(frame.camera.transform.columns.3.x, frame.camera.transform.columns.3.y, frame.camera.transform.columns.3.z)
        roomModel.noteHead(cameraPosition)
        if frame.timestamp - lastFloorRay > 1, case .normal = frame.camera.trackingState {
            lastFloorRay = frame.timestamp
            let query = ARRaycastQuery(origin: cameraPosition, direction: SIMD3(0, -1, 0), allowing: .estimatedPlane, alignment: .horizontal)
            if let hit = session.raycast(query).last { roomModel.noteFloorEstimate(hit.worldTransform.columns.3.y, time: frame.timestamp) }
        }
        lock.lock()
        if let captured { latest = captured }
        frameCount += 1
        framesSinceLog += 1
        lock.unlock()

        let state = Self.describe(frame.camera.trackingState)
        let now = frame.timestamp
        if state != lastState {
            log("[AR] Tracking \(state)")
            lastState = state
        }
        if !loggedImage, let captured {
            loggedImage = true
            let fx = captured.intrinsics.columns.0.x
            let fy = captured.intrinsics.columns.1.y
            let degrees = 180 / Float.pi
            let h = 2 * atan(Float(captured.imageWidth) / (2 * fx)) * degrees
            let v = 2 * atan(Float(captured.imageHeight) / (2 * fy)) * degrees
            let format = CVPixelBufferGetPixelFormatType(captured.pixelBuffer)
            let fourcc = String(bytes: [UInt8(format >> 24 & 0xff), UInt8(format >> 16 & 0xff), UInt8(format >> 8 & 0xff), UInt8(format & 0xff)], encoding: .ascii) ?? "?"
            log(String(format: "[Passthrough] Camera image %dx%d %@ (%d planes, %@, %@), %.0f x %.0f deg (%@ camera), intrinsics fx %.1f fy %.1f cx %.1f cy %.1f",
                       captured.imageWidth, captured.imageHeight, fourcc, CVPixelBufferGetPlaneCount(captured.pixelBuffer),
                       captured.luma.pixelFormat == .r16Unorm ? "16-bit" : "8-bit", captured.videoRange ? "video range" : "full range",
                       h, v, cameraName, fx, fy,
                       captured.intrinsics.columns.2.x, captured.intrinsics.columns.2.y))
        }
        if now - lastLog >= 5 {
            let elapsed = lastLog == 0 ? 0 : now - lastLog
            let rate = elapsed > 0 ? Double(framesSinceLog) / elapsed : 0
            let p = frame.camera.transform.columns.3
            log(String(format: "[AR] %@, camera %.1f fps, position (%.2f, %.2f, %.2f); %@", state, rate, p.x, p.y, p.z,
                       predictor.statusAndReset()))
            lastLog = now
            framesSinceLog = 0
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        abandonStart()
        SessionLog.shared.error("[AR] Session failed: \(error.localizedDescription)")
    }

    func sessionWasInterrupted(_ session: ARSession) {
        abandonStart()
        log("[AR] Session interrupted")
    }
    func sessionInterruptionEnded(_ session: ARSession) { log("[AR] Session interruption ended") }

    private static func describe(_ state: ARCamera.TrackingState) -> String {
        switch state {
        case .normal: return "normal"
        case .notAvailable: return "not available"
        case .limited(let reason):
            switch reason {
            case .initializing: return "limited (initializing)"
            case .excessiveMotion: return "limited (excessive motion)"
            case .insufficientFeatures: return "limited (insufficient features)"
            case .relocalizing: return "limited (relocalizing)"
            @unknown default: return "limited"
            }
        }
    }
}
