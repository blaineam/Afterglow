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
/// stamp, as soon as an accelerometer reading at or after that stamp has arrived. Gyro readings
/// before the first accelerometer reading are dropped; a reading whose stamp does not move
/// forward is dropped and counted. Both buffers are bounded: a stalled accelerometer drops the
/// oldest gyro readings (counted) instead of growing.
public struct ImuPairer: Sendable {
    public static let defaultCapacity = 256

    private var gyro: [(t: Int64, w: SIMD3<Double>)] = []
    private var lastAccel: (t: Int64, a: SIMD3<Double>)?
    private var lastGyroT: Int64?
    private let capacity: Int
    public private(set) var droppedOutOfOrder = 0
    public private(set) var droppedOverflow = 0
    public private(set) var droppedBeforeAccel = 0

    public init(capacity: Int = ImuPairer.defaultCapacity) {
        self.capacity = max(capacity, 1)
        gyro.reserveCapacity(self.capacity)
    }

    /// A gyro reading (rad/s, device axes). Returns nothing: pairs come out of `addAccel`.
    public mutating func addGyro(tNs: Int64, rate: SIMD3<Double>) -> [PairedImuSample] {
        if let last = lastGyroT, tNs <= last { droppedOutOfOrder += 1; return [] }
        lastGyroT = tNs
        guard let accel = lastAccel else { droppedBeforeAccel += 1; return [] }
        // An accelerometer reading at exactly this stamp pairs at once.
        if accel.t == tNs { return [PairedImuSample(tNs: tNs, gyro: rate, accel: accel.a)] }
        if gyro.count == capacity { gyro.removeFirst(); droppedOverflow += 1 }
        gyro.append((tNs, rate))
        return []
    }

    /// An accelerometer reading, already as specific force in m/s^2 (device axes). Returns the
    /// gyro readings it completes, in time order.
    public mutating func addAccel(tNs: Int64, specificForce a: SIMD3<Double>) -> [PairedImuSample] {
        if let last = lastAccel, tNs <= last.t { droppedOutOfOrder += 1; return [] }
        defer { lastAccel = (tNs, a) }
        guard let previous = lastAccel else { return [] }
        var out: [PairedImuSample] = []
        var used = 0
        for g in gyro {
            if g.t > tNs { break }
            used += 1
            if g.t < previous.t { continue }
            let f = Double(g.t - previous.t) / Double(tNs - previous.t)
            out.append(PairedImuSample(tNs: g.t, gyro: g.w, accel: previous.a + (a - previous.a) * f))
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
