import AfterglowPoseSeam
import CoreMotion
import simd

/// A camera pose ARKit delivered: when the image was taken and the camera's transform in the world
/// (x right, y up, -z forward in camera axes).
struct PoseSample: Sendable {
    var timestamp: Double
    var transform: simd_float4x4
}

/// Predicts the head pose ahead to the moment a frame will be on the screen. ARKit's pose is the
/// camera's at the time its image was taken, 30-50 ms before the frame built from it is displayed;
/// shown as it is, the picture lags a head turn by that much. The gyroscope runs at 100 Hz on a
/// clock ARKit shares (system uptime), so the rotation since the image is read off the device
/// motion attitude between the image's time and now, and the rest extrapolated from the latest
/// rotation rate. Position is extrapolated from the velocity between the last two ARKit poses.
///
/// CoreMotion's device axes (x along the short side, y along the long side towards the top, z out of
/// the screen) are turned into ARKit's camera axes, which are the device's held landscape right
/// (home button on the right): camera x = -device y, camera y = device x, camera z = device z.
/// Whether that mapping is right shows in the log: the predicted pose is checked against the pose
/// that then arrives, and `[Pose]` reports the error with and without prediction every five seconds.
final class PosePredictor: @unchecked Sendable {
    private let motion: MotionSource
    private let lock = NSLock()
    // The arithmetic (history, interpolation, caps, velocity, scoring) lives in the seam package,
    // where the host tests pin it; this class adds the lock, the motion source and the callbacks.
    private var math = PoseExtrapolator()

    var isRunning: Bool { motion.isRunning }
    /// Taps on the viewer, read off the same motion samples.
    let taps = HeadsetTapDetector()
    /// Called on the motion queue with 1 for a first tap and 2 for a double tap.
    var onTap: ((Int) -> Void)?
    /// Gravity and rotation rate, for the lock's reading of whether the viewer is still on.
    var onMotion: ((SIMD3<Double>, SIMD3<Double>, Double) -> Void)?

    /// `motion` is CoreMotion's fused device motion unless a test or another source passes its own.
    init(motion: MotionSource = DeviceMotionSource()) {
        self.motion = motion
    }

    func stop() {
        motion.stop()
        lock.lock()
        math.reset()
        lock.unlock()
    }

    /// The camera's rotation in a y-up world at `time`, from the attitude alone (3DoF): the
    /// camera stays at the origin. Nil before the first motion sample.
    func attitudeCameraTransform(at time: Double) -> simd_float4x4? {
        lock.lock()
        defer { lock.unlock() }
        return math.attitudeCameraTransform(at: time)
    }

    func start() {
        guard motion.isAvailable else {
            log("[Pose] No device motion: head pose is not predicted ahead")
            return
        }
        motion.start { [weak self] reading in
            guard let self else { return }
            self.lock.lock()
            self.math.add(reading)
            let count = self.math.motionCount
            self.lock.unlock()
            let a = reading.userAcceleration
            let tap = self.taps.feed(magnitude: Float(sqrt(a.x * a.x + a.y * a.y + a.z * a.z)), time: reading.timestamp)
            if tap != 0 { self.onTap?(tap) }
            if count % 25 == 0 {
                self.onMotion?(reading.gravity, reading.rotationRate, reading.timestamp)
            }
        }
        log("[Pose] Device motion at 100 Hz drives head prediction; camera axes = device axes turned 90 degrees about z")
    }

    /// A new pose from the source: scores the prediction that was possible for its time from the
    /// previous pose, and updates the velocity.
    func arrived(_ sample: PoseSample) {
        lock.lock()
        defer { lock.unlock() }
        math.arrived(timestamp: sample.timestamp, transform: sample.transform)
    }

    /// The camera's transform predicted for `time`, from `sample`.
    func predict(_ sample: PoseSample, to time: Double) -> simd_float4x4 {
        lock.lock()
        defer { lock.unlock() }
        return math.predict(timestamp: sample.timestamp, transform: sample.transform, to: time)
    }

    /// The error of predicting each pose from the one before, with the gyro and without, as
    /// `rms X deg predicted vs Y deg raw over N poses`; resets the tally.
    func statusAndReset() -> String {
        lock.lock()
        defer { lock.unlock() }
        return math.statusAndReset()
    }
}

/// Where the predictor's motion readings come from. CoreMotion's fused device motion in the app;
/// a test or a replay passes its own.
protocol MotionSource: AnyObject, Sendable {
    var isAvailable: Bool { get }
    var isRunning: Bool { get }
    /// Starts readings, delivered in time order on one serial queue.
    func start(_ handler: @escaping @Sendable (MotionReading) -> Void)
    func stop()
}

/// CoreMotion's device motion (attitude against a z-vertical reference, rotation rate, gravity,
/// user acceleration) at 100 Hz on a user-interactive serial queue, as the predictor always used.
final class DeviceMotionSource: MotionSource, @unchecked Sendable {
    private let motion = CMMotionManager()
    private let queue = OperationQueue()

    var isAvailable: Bool { motion.isDeviceMotionAvailable }
    var isRunning: Bool { motion.isDeviceMotionActive }

    func start(_ handler: @escaping @Sendable (MotionReading) -> Void) {
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInteractive
        motion.deviceMotionUpdateInterval = 1.0 / 100.0
        motion.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: queue) { data, error in
            guard let data else {
                if let error { log("[Pose] Device motion error: \(error.localizedDescription)") }
                return
            }
            let q = data.attitude.quaternion
            handler(MotionReading(timestamp: data.timestamp,
                                  attitude: simd_quatd(ix: q.x, iy: q.y, iz: q.z, r: q.w),
                                  rotationRate: SIMD3(data.rotationRate.x, data.rotationRate.y, data.rotationRate.z),
                                  gravity: SIMD3(data.gravity.x, data.gravity.y, data.gravity.z),
                                  userAcceleration: SIMD3(data.userAcceleration.x, data.userAcceleration.y, data.userAcceleration.z)))
        }
    }

    func stop() { motion.stopDeviceMotionUpdates() }
}

extension simd_float4x4 {
    /// The upper-left rotation, as a 3x3 (assumes no scale).
    var rotationOnly: simd_float3x3 {
        simd_float3x3(columns.0.xyz, columns.1.xyz, columns.2.xyz)
    }

    static func translation(_ t: SIMD3<Float>) -> simd_float4x4 {
        var m = matrix_identity_float4x4
        m.columns.3 = SIMD4(t, 1)
        return m
    }
}

extension SIMD4 where Scalar == Float {
    var xyz: SIMD3<Float> { SIMD3(x, y, z) }
}
