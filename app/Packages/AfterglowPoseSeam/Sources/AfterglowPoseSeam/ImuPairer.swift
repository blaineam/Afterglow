// SPDX-License-Identifier: AGPL-3.0-or-later

/// One IMU sample as the core takes it: nanoseconds on the IMU clock, gyro in rad/s and specific
/// force in m/s^2 (reads +g upward at rest), both in the device's axes.
public struct PairedImuSample: Sendable, Equatable {
    public var tNs: Int64
    public var gyro: SIMD3<Double>
    public var accel: SIMD3<Double>
    public init(tNs: Int64, gyro: SIMD3<Double>, accel: SIMD3<Double>) { self.tNs = tNs; self.gyro = gyro; self.accel = accel }
}

/// The platform's raw gyroscope and accelerometer arrive as two streams with their own stamps,
/// and their rates need not match (nothing here assumes either rate). The core takes one sample
/// with both, so each gyro reading is paired with the accelerometer interpolated linearly to its
/// stamp, as soon as accelerometer readings on both sides of that stamp have arrived.
///
/// The two streams are delivered separately and their order is not their stamp order: an
/// accelerometer reading stamped after a gyro reading may be delivered before it (how often
/// depends on the device and its scheduling). So the last few accelerometer readings are kept,
/// and a gyro reading that arrives late is paired against them. One older than all of them is
/// dropped and counted (`droppedLate`), never silently. Gyro readings before the first
/// accelerometer reading are dropped and counted; a reading whose stamp does not move forward
/// is dropped and counted. All buffers are bounded: a stalled accelerometer drops the oldest
/// gyro readings (counted) instead of growing.
public struct ImuPairer: Sendable {
    public static let defaultCapacity = 256
    /// Accelerometer readings kept for gyro readings delivered late. A memory bound, not a rate:
    /// what falls outside it is counted in `droppedLate`.
    public static let defaultAccelHistory = 64

    private var gyro: [(t: Int64, w: SIMD3<Double>)] = []
    private var accel: [(t: Int64, a: SIMD3<Double>)] = []   // oldest first, the newest last
    private var lastGyroT: Int64?
    private let capacity: Int, accelHistory: Int
    public private(set) var droppedOutOfOrder = 0
    public private(set) var droppedOverflow = 0
    public private(set) var droppedBeforeAccel = 0
    /// Gyro readings delivered after the accelerometer history had moved past their stamp.
    public private(set) var droppedLate = 0
    /// Gyro readings paired against the history (delivered after a later accelerometer reading).
    public private(set) var pairedLate = 0

    public init(capacity: Int = ImuPairer.defaultCapacity, accelHistory: Int = ImuPairer.defaultAccelHistory) {
        self.capacity = max(capacity, 1)
        self.accelHistory = max(accelHistory, 2)
        gyro.reserveCapacity(self.capacity)
        accel.reserveCapacity(self.accelHistory)
    }

    /// The accelerometer at stamp t, interpolated between the readings around it (t within them).
    private func accelAt(_ t: Int64) -> SIMD3<Double>? {
        guard let first = accel.first, let last = accel.last, t >= first.t, t <= last.t else { return nil }
        var hi = accel.count - 1
        while hi > 0 && accel[hi - 1].t >= t { hi -= 1 }
        let b = accel[hi]
        if b.t == t || hi == 0 { return b.a }
        let a = accel[hi - 1]
        let f = Double(t - a.t) / Double(b.t - a.t)
        return a.a + (b.a - a.a) * f
    }

    /// A gyro reading (rad/s, device axes). Returns its pair at once when the accelerometer has
    /// already passed its stamp; otherwise it waits for `addAccel`.
    public mutating func addGyro(tNs: Int64, rate: SIMD3<Double>) -> [PairedImuSample] {
        if let last = lastGyroT, tNs <= last { droppedOutOfOrder += 1; return [] }
        lastGyroT = tNs
        guard let newest = accel.last else { droppedBeforeAccel += 1; return [] }
        if tNs <= newest.t {
            guard let a = accelAt(tNs) else { droppedLate += 1; return [] }
            if tNs < newest.t { pairedLate += 1 }
            return [PairedImuSample(tNs: tNs, gyro: rate, accel: a)]
        }
        if gyro.count == capacity { gyro.removeFirst(); droppedOverflow += 1 }
        gyro.append((tNs, rate))
        return []
    }

    /// An accelerometer reading, already as specific force in m/s^2 (device axes). Returns the
    /// gyro readings it completes, in time order.
    public mutating func addAccel(tNs: Int64, specificForce a: SIMD3<Double>) -> [PairedImuSample] {
        if let last = accel.last, tNs <= last.t { droppedOutOfOrder += 1; return [] }
        accel.append((tNs, a))
        if accel.count > accelHistory { accel.removeFirst(accel.count - accelHistory) }
        guard accel.count >= 2 else { return [] }
        var out: [PairedImuSample] = []
        var used = 0
        for g in gyro {
            if g.t > tNs { break }
            used += 1
            // Waiting gyro readings are all later than the reading before this one.
            if let v = accelAt(g.t) { out.append(PairedImuSample(tNs: g.t, gyro: g.w, accel: v)) } else { droppedLate += 1 }
        }
        gyro.removeFirst(used)
        return out
    }
}

/// The platform conventions the app's samples come in, turned into the core's.
public enum PlatformConvention {
    /// Standard gravity, the definition of the unit "g" (not a measured value).
    public static let standardGravity = 9.80665

    /// CoreMotion's raw accelerometer reads the acceleration in g with gravity pulling down
    /// (lying screen-up at rest it reads z = -1). The core takes specific force in m/s^2, which
    /// reads +g upward at rest: the sign flips.
    public static func specificForce(fromAccelerometerG a: SIMD3<Double>) -> SIMD3<Double> {
        -a * standardGravity
    }

    /// A platform timestamp in seconds (system uptime, the clock CoreMotion and the camera's
    /// presentation stamps share on iOS) to the core's integer nanoseconds.
    public static func nanoseconds(_ seconds: Double) -> Int64 { Int64((seconds * 1e9).rounded()) }
    public static func seconds(_ ns: Int64) -> Double { Double(ns) * 1e-9 }
}
