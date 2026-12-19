// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation
import simd

/// One reading of the fused device motion: when, the attitude (reference frame from device) and
/// the rotation rate in device axes. The app's motion source makes these from CoreMotion; tests
/// make them by hand.
public struct MotionReading: Sendable, Equatable {
    public var timestamp: Double
    public var attitude: simd_quatd
    public var rotationRate: SIMD3<Double>
    public var gravity: SIMD3<Double>
    /// The user's own acceleration (gravity removed), in g, for the viewer-tap detector.
    public var userAcceleration: SIMD3<Double>

    public init(timestamp: Double, attitude: simd_quatd, rotationRate: SIMD3<Double>,
                gravity: SIMD3<Double> = SIMD3(0, 0, -1), userAcceleration: SIMD3<Double> = .zero) {
        self.timestamp = timestamp
        self.attitude = attitude
        self.rotationRate = rotationRate
        self.gravity = gravity
        self.userAcceleration = userAcceleration
    }
}

/// The arithmetic of the app's `PosePredictor`, lifted out unchanged so it can be tested on the
/// host with readings passed in (plan M1). Not thread-safe: the predictor holds its lock around
/// every call.
///
/// A pose's rotation is carried to a later time by the device's turn between the two times, read
/// off the motion history (interpolated inside it, extrapolated past its end at the last three
/// readings' mean rate for at most `rotationExtrapolationCap` seconds). Its position is carried by
/// the velocity between the last two poses for at most `positionExtrapolationCap` seconds, and
/// not at all when that velocity is above `maxTrustedSpeed` (a jump between poses is not a walk).
///
/// CoreMotion's device axes are turned into the camera axes of a phone held landscape right:
/// camera x = -device y, camera y = device x, camera z = device z (+90 degrees about z).
public struct PoseExtrapolator: Sendable {
    public static let rotationExtrapolationCap = 0.15
    public static let positionExtrapolationCap: Float = 0.1
    public static let maxTrustedSpeed: Float = 3
    public static let capacity = 64

    public static let cameraFromDevice = simd_quatd(angle: .pi / 2, axis: SIMD3(0, 0, 1))
    /// CoreMotion's reference frame (z up, x arbitrary) turned to y up.
    public static let worldFromReference = simd_quatd(angle: -.pi / 2, axis: SIMD3(1, 0, 0))

    private struct Sample: Sendable {
        var timestamp: Double
        var attitude: simd_quatd
        var rate: SIMD3<Double>
    }

    private var samples: [Sample] = []
    private var previous: (timestamp: Double, transform: simd_float4x4)?
    private var latest: (timestamp: Double, transform: simd_float4x4)?
    private(set) public var velocity = SIMD3<Float>(repeating: 0)
    private var errorPredicted: Double = 0
    private var errorRaw: Double = 0
    private var scored = 0
    private(set) public var motionCount = 0
    private var headingCorrection: simd_quatd?

    public init() {}

    public var sampleCount: Int { samples.count }

    /// A new motion reading.
    public mutating func add(_ reading: MotionReading) {
        samples.append(Sample(timestamp: reading.timestamp, attitude: reading.attitude, rate: reading.rotationRate))
        if samples.count > Self.capacity { samples.removeFirst() }
        motionCount += 1
    }

    /// Forgets the history, the poses and the 3DoF heading (the predictor's `stop`).
    public mutating func reset() {
        samples.removeAll()
        latest = nil
        previous = nil
        headingCorrection = nil
    }

    /// The camera's rotation in a y-up world at `time`, from the attitude alone (3DoF), with the
    /// heading at the first call taken as straight ahead (-z). Nil before the first reading.
    public mutating func attitudeCameraTransform(at time: Double) -> simd_float4x4? {
        guard let attitude = attitude(at: time) else { return nil }
        var worldFromCamera = Self.worldFromReference * attitude * Self.cameraFromDevice.inverse
        if headingCorrection == nil {
            let forward = worldFromCamera.act(SIMD3(0, 0, -1))
            // The heading of the forward view (about +y, zero along -z), undone: the first view
            // then looks along -z. (Until 2026-12-18 the sign was flipped, which doubled the
            // first heading instead of zeroing it.)
            let yaw = atan2(-forward.x, -forward.z)
            headingCorrection = simd_quatd(angle: -yaw, axis: SIMD3(0, 1, 0))
        }
        worldFromCamera = headingCorrection! * worldFromCamera
        let q = simd_quatf(vector: SIMD4<Float>(simd_normalize(worldFromCamera).vector))
        return simd_float4x4(q)
    }

    /// A new pose from the tracker: scores the gyro prediction of it from the previous pose and
    /// updates the velocity.
    public mutating func arrived(timestamp: Double, transform: simd_float4x4) {
        if let last = latest, timestamp > last.timestamp {
            let dt = Float(timestamp - last.timestamp)
            let actualPosition = Self.xyz(transform.columns.3)
            let lastPosition = Self.xyz(last.transform.columns.3)
            let v = (actualPosition - lastPosition) / max(dt, 1e-3)
            velocity = simd_mix(velocity, v, SIMD3(repeating: 0.5))

            let predictedRotation = predictedRotation(from: last.timestamp, transform: last.transform, to: timestamp)
            let actualRotation = simd_quatf(Self.rotation(transform))
            let rawRotation = simd_quatf(Self.rotation(last.transform))
            let ep = Double(Self.angleBetween(predictedRotation, actualRotation))
            let er = Double(Self.angleBetween(rawRotation, actualRotation))
            errorPredicted += ep * ep
            errorRaw += er * er
            scored += 1
        }
        previous = latest
        latest = (timestamp, transform)
    }

    /// The camera's transform predicted for `time` from a pose taken at `timestamp`.
    public func predict(timestamp: Double, transform: simd_float4x4, to time: Double) -> simd_float4x4 {
        let rotation = predictedRotation(from: timestamp, transform: transform, to: time)
        let dt = Float(min(max(time - timestamp, 0), Double(Self.positionExtrapolationCap)))
        let speed = simd_length(velocity)
        let v = speed > Self.maxTrustedSpeed ? SIMD3<Float>(repeating: 0) : velocity
        let position = Self.xyz(transform.columns.3) + v * dt
        var m = simd_float4x4(rotation)
        m.columns.3 = SIMD4(position, 1)
        return m
    }

    /// `rms X deg predicted vs Y deg raw over N poses, M motion samples`; resets the tally.
    public mutating func statusAndReset() -> String {
        let text: String
        if scored == 0 {
            text = "no poses scored"
        } else {
            let degrees = 180 / Double.pi
            text = String(format: "prediction rms %.2f deg vs %.2f deg unpredicted over %d poses, %d motion samples",
                          (errorPredicted / Double(scored)).squareRoot() * degrees,
                          (errorRaw / Double(scored)).squareRoot() * degrees, scored, motionCount)
        }
        errorPredicted = 0
        errorRaw = 0
        scored = 0
        motionCount = 0
        return text
    }

    private func predictedRotation(from timestamp: Double, transform: simd_float4x4, to time: Double) -> simd_quatf {
        let base = simd_quatf(Self.rotation(transform))
        guard let atSample = attitude(at: timestamp), let atTime = attitude(at: time) else { return base }
        let deltaDevice = atSample.inverse * atTime
        let deltaCamera = Self.cameraFromDevice * deltaDevice * Self.cameraFromDevice.inverse
        let delta = simd_quatf(vector: SIMD4<Float>(deltaCamera.vector))
        return simd_normalize(base * delta)
    }

    /// The attitude at a time: interpolated within the history, extrapolated past its end with the
    /// mean rate of the last three readings (one reading's rate is noisy, and carried 30-60 ms
    /// ahead it shook the world on a fast head, owner 2026-11-08).
    public func attitude(at time: Double) -> simd_quatd? {
        guard let first = samples.first, let last = samples.last else { return nil }
        if time <= first.timestamp { return first.attitude }
        if time >= last.timestamp {
            let dt = min(time - last.timestamp, Self.rotationExtrapolationCap)
            let recent = samples.suffix(3)
            let rate = recent.reduce(SIMD3<Double>.zero) { $0 + $1.rate } / Double(recent.count)
            return last.attitude * Self.rotation(rate: rate, seconds: dt)
        }
        var lo = 0
        var hi = samples.count - 1
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if samples[mid].timestamp <= time { lo = mid } else { hi = mid }
        }
        let a = samples[lo]
        let b = samples[hi]
        let t = (time - a.timestamp) / max(b.timestamp - a.timestamp, 1e-6)
        return simd_slerp(a.attitude, b.attitude, t)
    }

    static func rotation(rate: SIMD3<Double>, seconds: Double) -> simd_quatd {
        let angle = simd_length(rate) * seconds
        if angle < 1e-9 { return simd_quatd(angle: 0, axis: SIMD3(0, 0, 1)) }
        return simd_quatd(angle: angle, axis: simd_normalize(rate))
    }

    static func angleBetween(_ a: simd_quatf, _ b: simd_quatf) -> Float {
        let d = abs(simd_dot(a.vector, b.vector))
        return 2 * acos(min(d, 1))
    }

    static func rotation(_ m: simd_float4x4) -> simd_float3x3 {
        simd_float3x3(xyz(m.columns.0), xyz(m.columns.1), xyz(m.columns.2))
    }

    static func xyz(_ v: SIMD4<Float>) -> SIMD3<Float> { SIMD3(v.x, v.y, v.z) }
}
