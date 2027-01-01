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
/// Each frame's luma (the Y plane, 8-bit, as delivered: its own size and row padding, no copy)
/// goes to the core's own image front-end (ag_push_image), which tracks features in it for the
/// filter. The core reduces the image itself (by a power of two) only when its budget controller
/// finds from the measured frame cost that the full image does not fit (and starts an image wider
/// than the widest it was tested at halved); no size is assumed here. While the core's health is
/// below good the head pose shown is the motion sensors' attitude (3DoF), the fallback for poor
/// quality; once it has reported good health for a second its 6DoF pose is shown instead, handed
/// over without a jump (VioDisplayGate, PoseHandover). The front-end and filter are measured on
/// rendered images only: nothing of this has run on a phone yet.
///
/// Threads: the core belongs to the capture queue (IMU samples and frames both arrive there), so
/// the core is never called under a lock the render thread takes. After each frame the capture
/// queue publishes a small snapshot (the core's pose at the frame, its health and velocity); the
/// render thread reads that and the motion sensors' attitude only, under a lock held for a copy.
final class VIOController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, CameraSource, @unchecked Sendable {
    let hands: HandTracker?
    let predictor = PosePredictor()
    private(set) var cameraName = "none"
    private let textures: CameraTextures
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "afterglow.vio", qos: .userInteractive)
    private let imu = ImuCapture()
    // The person's tracker recording (Settings > Own tracker options > Record head tracking): only while
    // their switch is on, started and stopped here on the capture queue. nil when nothing records.
    private var recorder: TrackerRecordingWriter?
    private var recordingRequested = false          // under `lock`
    private var recordingEnd: TrackerRecordingRules.StopReason?   // under `lock`: set when a recording ended by itself, until taken
    private var recordingShown: (seconds: Double, images: Bool)?   // under `lock`

    // The core: capture queue only (never locked; the render thread never calls it).
    private var bridge: VioBridge?
    private var bridgeCamera: ReportedCamera?

    // What is shown, under a small lock: the capture queue publishes, the render thread reads and
    // moves the handover. Nothing slow runs under it.
    private let lock = NSLock()
    private var snapshot: VioSnapshot?
    private var gate = VioDisplayGate()
    private var handover = PoseHandover()
    private var latest: CapturedFrame?
    private var cameraUnusable = false        // no camera, the session failed, or no usable image
    private var displayChangesLogged = 0

    // Capture queue only.
    private var lastFrameNs: Int64 = 0
    private var thermalLevel = -1
    private var frames = 0
    private var outOfOrderFrames = 0
    private var cameraDrops = 0
    private var imuSamples = 0
    private var lastLog: Double = 0
    // Front-end counters over the log interval (capture queue only).
    private var feImages = 0, feFeatures = 0, feTracked = 0, fePrevFeatures = 0, feLastFeatures = 0
    private var feCostNs: Int64 = 0, feCostMaxNs: Int64 = 0
    private var unsupportedFormatLogged = false
    private var refusedInARow = 0
    private var firstRefusalLogged = false
    private var fieldOfView: Float = 0
    private weak var camera: AVCaptureDevice?
    private let deviceName: String

    init(device: MTLDevice, hands: HandTracker?) {
        self.hands = hands
        textures = CameraTextures(device: device)
        deviceName = Self.machine()
        super.init()
    }

    var degreesOfFreedom: Int {
        lock.lock(); defer { lock.unlock() }
        return gate.display == .core6DoF ? 6 : 3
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
        if cameraUnusable { return "notAvailable" }
        return Self.trackingName(snapshot?.health ?? .initialising)
    }

    /// The pill's state from the published snapshot: starting until the first frame, "no camera"
    /// only when the camera could not be opened or delivers nothing the core can use.
    var badgeState: TrackerBadgeState {
        lock.lock(); defer { lock.unlock() }
        if cameraUnusable { return .noCamera }
        guard let snapshot else { return .starting }
        // The pill follows what is shown (the gate), not every flicker of the health.
        if gate.display == .core6DoF { return .tracking }
        return snapshot.health == .good ? .limited : TrackerBadgeState.from(health: snapshot.health)
    }

    func predictedCameraTransform(at time: Double) -> simd_float4x4? {
        lock.lock(); defer { lock.unlock() }
        return shownTransformLocked(at: time, commit: true)
    }

    func start() {
        predictor.start()
        queue.async { [self] in
            configureAndRun()
            imu.start(on: queue) { [weak self] sample in self?.imuArrived(sample) }
        }
    }

    func stop() {
        // A recording does not survive the camera stopping (backgrounded, switched away): it ends
        // now and the switch is turned off by the renderer, so it never restarts without the person.
        lock.lock()
        if recordingRequested { recordingEnd = .appStopped; recordingRequested = false }
        lock.unlock()
        queue.async { [self] in
            session.stopRunning()
            imu.stop()
            endRecording(.appStopped)
            log("[VIO] Session stopped")
        }
        // A resume starts from the attitude again: a snapshot from before the pause is stale and
        // the gate must see a second of good health again before the 6DoF pose is shown.
        lock.lock()
        snapshot = nil
        gate = VioDisplayGate()
        displayChangesLogged = 0
        lock.unlock()
        predictor.stop()
    }

    // MARK: Tracker recording (the person's opt-in)

    /// What the pill shows: nil when nothing records.
    var recordingProgress: (seconds: Double, images: Bool)? {
        lock.lock(); defer { lock.unlock() }
        return recordingShown
    }

    /// Called every frame by the renderer with the person's switches. Starts a recording only on
    /// the switch going on (never by itself), stops it on the switch going off, and says when it
    /// ended by itself (size or time cap, the camera stopping, a write failure) so the renderer
    /// can turn the switch off. Images are decided at the start and stay as they were.
    func reconcileRecording(switchOn: Bool, imagesOn: Bool) -> TrackerRecordingRules.StopReason? {
        lock.lock()
        if let ended = recordingEnd { recordingEnd = nil; recordingRequested = false; lock.unlock(); return ended }
        let change = switchOn != recordingRequested
        if change { recordingRequested = switchOn }
        lock.unlock()
        guard change else { return nil }
        queue.async { [self] in
            if switchOn { startRecording(images: imagesOn) } else { endRecording(.user) }
        }
        return nil
    }

    /// Capture queue.
    private func startRecording(images: Bool) {
        guard recorder == nil else { return }
        do {
            let made = try TrackerRecordingStore.app.create(now: Date(), imagesIncluded: images, deviceModel: deviceName,
                                                            osVersion: RecordingFacts.osVersion, appVersion: RecordingFacts.appVersion, camera: cameraName)
            recorder = TrackerRecordingWriter(folder: made.folder, images: images, meta: made.meta, log: { log($0) })
            lock.lock(); recordingShown = (0, images); lock.unlock()
        } catch {
            if case TrackerRecordingStore.StoreError.notEnoughSpace = error { log("[VIO] Not enough free space for a tracker recording") }
            log("[VIO] Tracker recording could not start: \(error.localizedDescription)")
            lock.lock(); recordingEnd = .failed; lock.unlock()
        }
    }

    /// Capture queue.
    private func endRecording(_ reason: TrackerRecordingRules.StopReason) {
        guard let writer = recorder else { return }
        recorder = nil
        let meta = writer.finish(reason: reason)
        TrackerRecordingStore.app.setActive(nil)
        lock.lock()
        recordingShown = nil
        if reason != .user, recordingEnd == nil { recordingEnd = TrackerRecordingRules.StopReason(rawValue: meta.stoppedBecause) ?? reason }
        lock.unlock()
    }

    // MARK: Inputs (capture queue)

    private func imuArrived(_ sample: PairedImuSample) {
        imuSamples += 1
        bridge?.push(sample)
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

        let format = CVPixelBufferGetPixelFormatType(buffer)
        // 8-bit 4:2:0 only (what the session asks for); the luma plane is read in place.
        let eightBit = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        if !eightBit && !unsupportedFormatLogged {
            unsupportedFormatLogged = true
            log("[VIO] Camera delivers \(PixelLayout.name(format)), not 8-bit 4:2:0: the front-end gets no image")
            lock.lock(); cameraUnusable = true; lock.unlock()
        }
        if eightBit { CVPixelBufferLockBaseAddress(buffer, .readOnly) }
        defer { if eightBit { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) } }
        let plane = eightBit ? CVPixelBufferGetBaseAddressOfPlane(buffer, 0) : nil
        let planeWidth = CVPixelBufferGetWidthOfPlane(buffer, 0), planeHeight = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let planeStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)

        if bridge == nil || bridgeCamera?.width != width || bridgeCamera?.height != height {
            // The first frame (or a new image size): the core starts from what the platform reports now.
            bridge = VioBridge(camera: reported)
            bridgeCamera = reported
            log("[VIO] Core (ABI \(VioBridge.abiVersion)) started from the reported camera \(width)x\(height), fx \(Int(reported.fx)) fy \(Int(reported.fy))")
        }
        let level = ProcessInfo.processInfo.thermalState.rawValue
        let thermalChanged = level != thermalLevel
        if thermalChanged { bridge?.setThermal(platformLevel: level) }
        // The luma plane itself (its own size and row padding) to the core's front-end; a frame
        // with no readable luma still teaches the timing. The cost is the core call alone.
        var pushedImage = false
        let began = DispatchTime.now().uptimeNanoseconds
        if let plane, planeWidth >= 32, planeHeight >= 32, planeStride >= planeWidth {
            let rc = bridge?.pushImage(tNs: tNs, exposureNs: max(0, exposureNs), width: planeWidth, height: planeHeight, stride: planeStride,
                                       luma: plane.assumingMemoryBound(to: UInt8.self)) ?? VioBridge.noCore
            pushedImage = rc == VioBridge.ok
            // A refused image: the core still takes the frame's timing itself (as a frame with no
            // tracks), so nothing is pushed again here. The first refusal is logged with its code.
            if !pushedImage {
                refusedInARow += 1
                if !firstRefusalLogged { firstRefusalLogged = true; log("[VIO] The core refused an image (code \(rc)); its timing was kept") }
            } else {
                refusedInARow = 0
            }
        } else {
            bridge?.pushFrame(tNs: tNs, exposureNs: max(0, exposureNs), points: [])
            refusedInARow += 1
        }
        let cost = Int64(DispatchTime.now().uptimeNanoseconds - began)
        bridge?.reportFrameCost(ns: cost)
        let snap = bridge?.snapshot(at: tNs)
        let health = snap?.health ?? .initialising
        if pushedImage, let s = bridge?.frontEndStats {
            feImages += 1
            feFeatures += Int(s.features)
            feTracked += Int(s.tracked)
            fePrevFeatures += feLastFeatures
            feLastFeatures = Int(s.features)
            feCostNs += cost
            feCostMaxNs = max(feCostMaxNs, cost)
        }
        // About two seconds of frames without a usable image: the pill says so ("no camera").
        let unusable = refusedInARow > 60
        lock.lock()
        let shownDoF = gate.display == .core6DoF ? 6 : 3
        snapshot = snap
        if !unsupportedFormatLogged { cameraUnusable = unusable }
        // The hands' camera pose: what would be shown at the frame's time, without moving the
        // handover (only the render thread moves it, at its own display times).
        let cameraTransform = shownTransformLocked(at: timestamp, commit: false) ?? matrix_identity_float4x4
        lock.unlock()

        if let recorder {
            recorder.begin(device: deviceName, camera: reported)
            if thermalChanged { recorder.thermal(tNs: tNs, level: level) }
            recorder.frame(tNs: tNs, exposureNs: exposureNs)
            recorder.cost(tNs: tNs, ns: cost)
            recorder.health(tNs: tNs, health: "\(health)", features: pushedImage ? feLastFeatures : 0, tracked: pushedImage ? Int(bridge?.frontEndStats.tracked ?? 0) : 0, shownDoF: shownDoF)
            // Images only when the person opted into them: a grayscale copy, reduced for the file (the tracker reads the plane in place).
            if recorder.images, let plane {
                let bytes = UnsafeBufferPointer(start: plane.assumingMemoryBound(to: UInt8.self), count: planeStride * planeHeight)
                let small = LumaExport.downscale(bytes, width: planeWidth, height: planeHeight, stride: planeStride,
                                                 factor: LumaExport.factor(width: planeWidth, maxWidth: TrackerRecordingRules.imageMaxWidth))
                recorder.luma(tNs: tNs, width: small.width, height: small.height, bytes: small.pixels)
            }
            let status = recorder.status
            lock.lock(); recordingShown = (status.seconds, recorder.images); lock.unlock()
            if let why = status.mustStop { endRecording(why) }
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

    /// The core's pose (from the published snapshot, carried to `time`) while the gate shows it,
    /// else the attitude; handed over without a jump. `commit`: the render thread, which moves
    /// the gate and the handover; the capture queue only reads (`commit` false).
    private func shownTransformLocked(at time: Double, commit: Bool) -> simd_float4x4? {
        let tNs = PlatformConvention.nanoseconds(time)
        var display = gate.display
        if commit, let snapshot {
            display = gate.update(health: snapshot.health, at: Double(snapshot.tNs) * 1e-9)
            if gate.changes != displayChangesLogged {
                // At most one line per change, and the 5 s status line counts them too.
                displayChangesLogged = gate.changes
                log(display == .core6DoF ? "[VIO] Showing the tracker's 6DoF pose" : "[VIO] Tracker not good: showing the motion sensors' attitude (3DoF)")
            }
        }
        if display == .core6DoF, let snapshot {
            let then = predictor.attitudeCameraTransform(at: Double(snapshot.tNs) * 1e-9), now = predictor.attitudeCameraTransform(at: time)
            let turn = then.flatMap { a in now.map { VioSnapshot.cameraTurn(from: a, to: $0) } }
            let raw = snapshot.transform(at: tNs, cameraTurn: turn)
            return commit ? handover.show(raw, from: .core6DoF) : handover.preview(raw, from: .core6DoF)
        }
        guard let attitude = predictor.attitudeCameraTransform(at: time) else { return nil }
        return commit ? handover.show(attitude, from: .attitude3DoF) : handover.preview(attitude, from: .attitude3DoF)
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
            lock.lock(); cameraUnusable = true; lock.unlock()
            return
        }
        cameraName = choice.rawValue
        do {
            let input = try AVCaptureDeviceInput(device: device)
            session.beginConfiguration()
            session.sessionPreset = .inputPriority
            guard session.canAddInput(input) else {
                log("[VIO] Cannot add the \(choice.rawValue) camera"); session.commitConfiguration()
                lock.lock(); cameraUnusable = true; lock.unlock()
                return
            }
            session.addInput(input)
            let output = AVCaptureVideoDataOutput()
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: queue)
            guard session.canAddOutput(output) else {
                log("[VIO] Cannot add the video output"); session.commitConfiguration()
                lock.lock(); cameraUnusable = true; lock.unlock()
                return
            }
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
            lock.lock(); cameraUnusable = true; lock.unlock()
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

    /// Every 5 s (rate-limited on the frames' own clock): the camera and IMU counters, then one
    /// [VIO] line for the tracker: features per image, how many of the last image's tracks were
    /// followed into the next (survival), the tracker's cost per image (front-end and filter
    /// together, measured here around the core call), the working image size and the health.
    private func logStatus(now: Double, tNs: Int64) {
        guard now - lastLog >= 5 else { return }
        let elapsed = lastLog == 0 ? 0 : now - lastLog
        lastLog = now
        let status = bridge?.status(at: tNs) ?? "no core"
        let health = bridge.map { "\($0.pose(at: tNs).health)" } ?? "no core"
        let fe = bridge?.frontEndStats
        lock.lock()
        let display = (gate.display == .core6DoF ? "6DoF from the tracker" : "3DoF attitude") + " (\(gate.changes) changes so far)"
        lock.unlock()
        let d = imu.dropped
        log(String(format: "[VIO] %@ camera %.1f fps, %d IMU samples (dropped %d out of order, %d overflow, %d before the accelerometer, %d late; %d paired late), %d camera drops, %d frames out of order; showing %@; core: %@",
                   cameraName, elapsed > 0 ? Double(frames) / elapsed : 0, imuSamples, d.outOfOrder, d.overflow, d.beforeAccel, d.late, d.pairedLate, cameraDrops, outOfOrderFrames, display, status))
        log(TrackerLogLine.text(images: feImages, features: feFeatures, tracked: feTracked, previousFeatures: fePrevFeatures,
                                costNs: feCostNs, worstCostNs: feCostMaxNs, workingWidth: Int(fe?.image_width ?? 0),
                                workingHeight: Int(fe?.image_height ?? 0), reduction: Int(fe?.reduction ?? 1), health: health))
        frames = 0
        imuSamples = 0
        cameraDrops = 0
        feImages = 0; feFeatures = 0; feTracked = 0; fePrevFeatures = 0; feCostNs = 0; feCostMaxNs = 0
    }

    private static func machine() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
