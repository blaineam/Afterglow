import AfterglowPoseSeam
import AVFoundation
import Foundation
import Metal
import simd

/// The own visual-inertial tracker as a camera source (plan docs/plans/own-6dof-tracker.md, M1
/// seam; the full source is M4). Experimental. Selected by the Settings window's "Own tracker"
/// switch (off by default, saved) or the hidden developer launch option `poseSource 2`; ARKit
/// stays the default.
///
/// It opens the widest back camera the phone lists (the ultra-wide, else the wide), 8-bit
/// full-range 4:2:0, with the intrinsics the system delivers per frame as the core's starting
/// guess, and reads the raw gyroscope and accelerometer with their own timestamps. Frames and
/// motion samples go to the core (core/vio through VioBridge) on one serial queue, with the
/// stamps the platform gave them: the core finds the rates, the camera-to-IMU time offset and
/// the calibration from the data, and its budget follows the measured cost and the thermal state.
///
/// Each frame's luma (the Y plane, box-reduced by a whole factor to at most `trackerMaxWidth`)
/// goes to the core's own image front-end (ag_push_image), which tracks features in it for the
/// filter. While the core's health is below good the head pose shown is the motion sensors'
/// attitude (3DoF), the fallback for poor quality; when it reports good health its 6DoF pose is
/// shown instead, handed over without a jump (PoseHandover). The front-end and filter are
/// measured on rendered images only: nothing of this has run on a phone yet.
final class VIOController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, CameraSource, @unchecked Sendable {
    let hands: HandTracker?
    let predictor = PosePredictor()
    private(set) var cameraName = "none"
    private let textures: CameraTextures
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "afterglow.vio", qos: .userInteractive)
    private let imu = ImuCapture()
    private let recorder: VioTraceRecorder?

    // The core and what is shown, under one lock: the capture queue writes, the renderer reads.
    private let lock = NSLock()
    private var bridge: VioBridge?
    private var bridgeCamera: ReportedCamera?
    private var handover = PoseHandover()
    private var shown = VioDisplay.attitude3DoF
    private var latest: CapturedFrame?

    // Capture queue only.
    private var lastFrameNs: Int64 = 0
    private var thermalLevel = -1
    private var frames = 0
    private var outOfOrderFrames = 0
    private var cameraDrops = 0
    private var imuSamples = 0
    private var lastLog: Double = 0
    private var fieldOfView: Float = 0
    private weak var camera: AVCaptureDevice?
    private let deviceName: String

    init(device: MTLDevice, hands: HandTracker?, recordTrace: Bool, recordPixels: Bool) {
        self.hands = hands
        textures = CameraTextures(device: device)
        recorder = recordTrace ? VioTraceRecorder(pixels: recordPixels) : nil
        deviceName = Self.machine()
        super.init()
    }

    var degreesOfFreedom: Int {
        lock.lock(); defer { lock.unlock() }
        return shown == .core6DoF ? 6 : 3
    }

    var latestFrame: CapturedFrame? {
        lock.lock(); defer { lock.unlock() }
        return latest
    }

    /// No surfaces from this source yet (plan M6).
    var room: RoomModel? { nil }
    func setScanning(_ on: Bool) {}

    var trackingState: String {
        lock.lock(); defer { lock.unlock() }
        guard let bridge else { return "notAvailable" }
        return Self.trackingName(bridge.pose(at: lastFrameNsLocked).health)
    }
    private var lastFrameNsLocked: Int64 = 0

    func predictedCameraTransform(at time: Double) -> simd_float4x4? {
        lock.lock(); defer { lock.unlock() }
        return shownTransformLocked(at: time)
    }

    func start() {
        predictor.start()
        queue.async { [self] in
            configureAndRun()
            imu.start(on: queue) { [weak self] sample in self?.imuArrived(sample) }
        }
    }

    func stop() {
        queue.async { [self] in
            session.stopRunning()
            imu.stop()
            recorder?.finish()
            log("[VIO] Session stopped")
        }
        predictor.stop()
    }

    /// The widest luma the front-end is given: the frame is reduced by the smallest whole factor
    /// that brings it there (the same reduction the trace recorder writes). A cost choice over
    /// the size the device reports, not a property of any phone; the core's budget does the rest.
    static let trackerMaxWidth = VioTraceRecorder.pixelMaxWidth

    // MARK: Inputs (capture queue)

    private func imuArrived(_ sample: PairedImuSample) {
        imuSamples += 1
        lock.lock()
        bridge?.push(sample)
        lock.unlock()
        recorder?.imu(sample)
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        cameraDrops += 1
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        // The frame's stamp on the host clock, the one CoreMotion's stamps are on; whatever offset
        // remains between the two is estimated by the core, never assumed.
        let pts = CMSyncConvertTime(CMSampleBufferGetPresentationTimeStamp(sampleBuffer), from: session.synchronizationClock ?? CMClockGetHostTimeClock(),
                                    to: CMClockGetHostTimeClock())
        let timestamp = pts.seconds
        let tNs = PlatformConvention.nanoseconds(timestamp)
        guard tNs > lastFrameNs else { outOfOrderFrames += 1; return }
        lastFrameNs = tNs
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let k = intrinsics(sampleBuffer, width: width, height: height)
        let reported = ReportedCamera(width: width, height: height, intrinsics: k)
        let exposureNs = camera.map { PlatformConvention.nanoseconds($0.exposureDuration.seconds) } ?? 0

        let began = DispatchTime.now().uptimeNanoseconds
        let small = trackerLuma(buffer)
        lock.lock()
        if bridge == nil || bridgeCamera?.width != width || bridgeCamera?.height != height {
            // The first frame (or a new image size): the core starts from what the platform reports now.
            bridge = VioBridge(camera: reported)
            bridgeCamera = reported
            log("[VIO] Core (ABI \(VioBridge.abiVersion)) started from the reported camera \(width)x\(height), fx \(Int(reported.fx)) fy \(Int(reported.fy))")
        }
        let level = ProcessInfo.processInfo.thermalState.rawValue
        let thermalChanged = level != thermalLevel
        if thermalChanged { bridge?.setThermal(platformLevel: level) }
        // The image to the core's front-end; a frame with no readable luma still teaches the timing.
        if let small {
            small.pixels.withUnsafeBufferPointer { p in
                _ = bridge?.pushImage(tNs: tNs, exposureNs: exposureNs, width: small.width, height: small.height, stride: small.width, luma: p.baseAddress!)
            }
        } else {
            bridge?.pushFrame(tNs: tNs, exposureNs: exposureNs, points: [])
        }
        lastFrameNsLocked = tNs
        let cost = Int64(DispatchTime.now().uptimeNanoseconds - began)
        bridge?.reportFrameCost(ns: cost)
        let health = bridge?.pose(at: tNs).health ?? .initialising
        let cameraTransform = shownTransformLocked(at: timestamp) ?? matrix_identity_float4x4
        lock.unlock()

        if let recorder {
            recorder.begin(device: deviceName, camera: reported)
            if thermalChanged { recorder.thermal(tNs: tNs, level: level) }
            recorder.frame(tNs: tNs, exposureNs: exposureNs, points: [])
            recorder.cost(tNs: tNs, ns: cost)
            if recorder.pixels, let small { recorder.luma(tNs: tNs, width: small.width, height: small.height, bytes: small.pixels) }
        }
        thermalLevel = level

        let pose = PoseSample(timestamp: timestamp, transform: cameraTransform)
        let captured = textures.frame(pose: pose, intrinsics: k, buffer: buffer)
        lock.lock()
        if let captured { latest = captured }
        lock.unlock()
        frames += 1
        hands?.submit(HandImage(pixelBuffer: buffer, timestamp: timestamp, intrinsics: k, width: width, height: height,
                                cameraTransform: cameraTransform, sceneDepth: nil, trackingState: Self.trackingName(health)))
        logStatus(now: timestamp, tNs: tNs)
    }

    // MARK: Pose shown

    /// The core's pose while its health is good, else the attitude; handed over without a jump.
    private func shownTransformLocked(at time: Double) -> simd_float4x4? {
        let tNs = PlatformConvention.nanoseconds(time)
        if let bridge {
            let pose = bridge.pose(at: tNs)
            if VioDisplay.choose(health: pose.health) == .core6DoF {
                if shown != .core6DoF { log("[VIO] Showing the tracker's 6DoF pose") }
                shown = .core6DoF
                return handover.show(pose.cameraTransform, from: .core6DoF)
            }
        }
        guard let attitude = predictor.attitudeCameraTransform(at: time) else { return nil }
        if shown != .attitude3DoF { log("[VIO] Tracker not good: showing the motion sensors' attitude (3DoF)") }
        shown = .attitude3DoF
        return handover.show(attitude, from: .attitude3DoF)
    }

    static func trackingName(_ health: TrackerHealth) -> String {
        switch health {
        case .good: return "normal"
        case .initialising, .degraded: return "limited"
        case .lost: return "notAvailable"
        }
    }

    // MARK: Camera

    private func configureAndRun() {
        let ultra = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
        let wide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        guard let choice = TrackerCamera.choose(hasUltraWide: ultra != nil, hasWide: wide != nil),
              let device = choice == .ultraWide ? ultra : wide else {
            log("[VIO] No back camera: the own tracker cannot run")
            return
        }
        cameraName = choice.rawValue
        do {
            let input = try AVCaptureDeviceInput(device: device)
            session.beginConfiguration()
            session.sessionPreset = .inputPriority
            guard session.canAddInput(input) else { log("[VIO] Cannot add the \(choice.rawValue) camera"); session.commitConfiguration(); return }
            session.addInput(input)
            let output = AVCaptureVideoDataOutput()
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: queue)
            guard session.canAddOutput(output) else { log("[VIO] Cannot add the video output"); session.commitConfiguration(); return }
            session.addOutput(output)
            // The format, from what this device lists: 4:3, 8-bit full range, at most 1920 wide,
            // the fastest frame rate up to 60, then the largest. A rule over the list, not a model table.
            let chosen = device.formats.filter { format in
                let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                let fourByThree = abs(Float(dims.width) / Float(dims.height) - 4.0 / 3.0) < 0.05
                return fourByThree && dims.width <= 1920
                    && CMFormatDescriptionGetMediaSubType(format.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            }.max { a, b in
                let ra = min(a.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0, 60)
                let rb = min(b.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0, 60)
                if ra != rb { return ra < rb }
                return CMVideoFormatDescriptionGetDimensions(a.formatDescription).width < CMVideoFormatDescriptionGetDimensions(b.formatDescription).width
            }
            try device.lockForConfiguration()
            if let chosen {
                device.activeFormat = chosen
                let rate = min(chosen.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0, 60)
                // Only a rate one of the format's ranges holds (another raises an exception).
                if rate >= 1, chosen.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= rate && rate <= $0.maxFrameRate }) {
                    let duration = CMTime(value: 1000, timescale: CMTimeScale(rate * 1000))
                    device.activeVideoMinFrameDuration = duration
                    device.activeVideoMaxFrameDuration = duration
                }
            }
            fieldOfView = device.activeFormat.videoFieldOfView
            device.unlockForConfiguration()
            if let connection = output.connection(with: .video) {
                if connection.isCameraIntrinsicMatrixDeliverySupported { connection.isCameraIntrinsicMatrixDeliveryEnabled = true }
                if connection.isVideoRotationAngleSupported(0) { connection.videoRotationAngle = 0 }
                // The core refines a lens model itself; the raw image is what it models best.
                if connection.isVideoStabilizationSupported { connection.preferredVideoStabilizationMode = .off }
            }
            session.commitConfiguration()
            camera = device
            session.startRunning()
            let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
            log(String(format: "[VIO] %@ camera running: %dx%d, field of view %.0f deg, intrinsics %@", choice.rawValue, dims.width, dims.height, fieldOfView,
                       output.connection(with: .video)?.isCameraIntrinsicMatrixDeliveryEnabled == true ? "from the connection" : "from the field of view"))
        } catch {
            log("[VIO] Camera failed: \(error.localizedDescription)")
        }
    }

    /// The connection's intrinsics for this frame, else a centred pinhole from the field of view.
    private func intrinsics(_ sampleBuffer: CMSampleBuffer, width: Int, height: Int) -> simd_float3x3 {
        if let data = CMGetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix, attachmentModeOut: nil) as? Data,
           data.count >= MemoryLayout<matrix_float3x3>.size {
            return data.withUnsafeBytes { $0.load(as: matrix_float3x3.self) }
        }
        let fx = Float(width) / 2 / tan(fieldOfView * .pi / 180 / 2)
        return simd_float3x3(columns: (SIMD3(fx, 0, 0), SIMD3(0, fx, 0), SIMD3(Float(width) / 2, Float(height) / 2, 1)))
    }

    /// Debug pixels (only with `vioTracePixels 1`): the luma plane reduced to the working size.
    /// The frame's luma at the front-end's working size, or nil when the frame is not 8-bit 4:2:0.
    private func trackerLuma(_ buffer: CVPixelBuffer) -> (width: Int, height: Int, pixels: [UInt8])? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0), height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let plane = UnsafeBufferPointer(start: base.assumingMemoryBound(to: UInt8.self), count: stride * height)
        let small = LumaExport.downscale(plane, width: width, height: height, stride: stride,
                                         factor: LumaExport.factor(width: width, maxWidth: Self.trackerMaxWidth))
        return small.width >= 32 && small.height >= 32 ? small : nil
    }

    private func logStatus(now: Double, tNs: Int64) {
        guard now - lastLog >= 5 else { return }
        let elapsed = lastLog == 0 ? 0 : now - lastLog
        lastLog = now
        lock.lock()
        let status = bridge?.status(at: tNs) ?? "no core"
        let display = shown == .core6DoF ? "6DoF from the tracker" : "3DoF attitude"
        lock.unlock()
        let d = imu.dropped
        log(String(format: "[VIO] %@ camera %.1f fps, %d IMU samples (dropped %d out of order, %d overflow, %d before the accelerometer, %d late; %d paired late), %d camera drops, %d frames out of order; showing %@; core: %@",
                   cameraName, elapsed > 0 ? Double(frames) / elapsed : 0, imuSamples, d.outOfOrder, d.overflow, d.beforeAccel, d.late, d.pairedLate, cameraDrops, outOfOrderFrames, display, status))
        frames = 0
        imuSamples = 0
        cameraDrops = 0
    }

    private static func machine() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
