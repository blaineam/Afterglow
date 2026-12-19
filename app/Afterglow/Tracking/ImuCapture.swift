import AfterglowPoseSeam
import CoreMotion

/// The raw gyroscope and accelerometer for the own tracker (not CoreMotion's fused device motion,
/// whose filtering the tracker would have to undo), each with its own timestamps, paired into the
/// core's samples (ImuPairer). It asks for the fastest updates; the system gives what this device
/// can, and the core measures the real rates from the stamps, so no rate is assumed here.
final class ImuCapture: @unchecked Sendable {
    private let motion = CMMotionManager()
    private let operations = OperationQueue()
    private var pairer = ImuPairer()
    private var onSample: ((PairedImuSample) -> Void)?

    /// Both sensors present.
    var isAvailable: Bool { motion.isGyroAvailable && motion.isAccelerometerAvailable }
    var dropped: (outOfOrder: Int, overflow: Int, beforeAccel: Int, late: Int, pairedLate: Int) {
        (pairer.droppedOutOfOrder, pairer.droppedOverflow, pairer.droppedBeforeAccel, pairer.droppedLate, pairer.pairedLate)
    }

    /// Starts both sensors. `queue` is the serial queue every reading (and so every paired sample)
    /// is handled on; the caller reads `dropped` only on the same queue.
    func start(on queue: DispatchQueue, _ handler: @escaping (PairedImuSample) -> Void) {
        guard isAvailable else {
            log("[VIO] No raw gyroscope or accelerometer: the own tracker gets no motion samples")
            return
        }
        operations.underlyingQueue = queue
        operations.maxConcurrentOperationCount = 1
        onSample = handler
        // A request: the system caps it at this device's fastest rate.
        motion.gyroUpdateInterval = 0.001
        motion.accelerometerUpdateInterval = 0.001
        motion.startGyroUpdates(to: operations) { [weak self] data, _ in
            guard let self, let data else { return }
            let r = data.rotationRate
            for s in self.pairer.addGyro(tNs: PlatformConvention.nanoseconds(data.timestamp), rate: SIMD3(r.x, r.y, r.z)) { self.onSample?(s) }
        }
        motion.startAccelerometerUpdates(to: operations) { [weak self] data, _ in
            guard let self, let data else { return }
            let a = data.acceleration
            let force = PlatformConvention.specificForce(fromAccelerometerG: SIMD3(a.x, a.y, a.z))
            for s in self.pairer.addAccel(tNs: PlatformConvention.nanoseconds(data.timestamp), specificForce: force) { self.onSample?(s) }
        }
        log("[VIO] Raw gyroscope and accelerometer started at the device's fastest rate")
    }

    func stop() {
        motion.stopGyroUpdates()
        motion.stopAccelerometerUpdates()
    }
}
