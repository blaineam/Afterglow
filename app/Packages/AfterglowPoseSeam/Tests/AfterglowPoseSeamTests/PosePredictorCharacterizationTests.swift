// Characterization of the head prediction the app ships (PosePredictor, through the lifted
// PoseExtrapolator): these pin today's behaviour so the seam refactor and later sources cannot
// change it unnoticed. Plan M1 names three: rotation extrapolation capped at 0.15 s, position
// extrapolation capped at 0.1 s, velocity above 3 m/s ignored.
import XCTest
import simd
@testable import AfterglowPoseSeam

final class PosePredictorCharacterizationTests: XCTestCase {
    /// Readings at 100 Hz turning about the device's z axis at `rate` rad/s from `t0`.
    func feed(_ e: inout PoseExtrapolator, rate: Double, from t0: Double = 0, count: Int = 20, hz: Double = 100) {
        for i in 0..<count {
            let t = t0 + Double(i) / hz
            let attitude = simd_quatd(angle: rate * (t - t0), axis: SIMD3(0, 0, 1))
            e.add(MotionReading(timestamp: t, attitude: attitude, rotationRate: SIMD3(0, 0, rate)))
        }
    }

    func angle(_ q: simd_quatd) -> Double { 2 * acos(min(abs(q.real), 1)) }

    func testRotationExtrapolationStopsAtFifteenHundredthsOfASecond() throws {
        var e = PoseExtrapolator()
        feed(&e, rate: 1.0)
        let last = 0.19
        let atCap = try XCTUnwrap(e.attitude(at: last + 0.15))
        let beyond = try XCTUnwrap(e.attitude(at: last + 0.5))
        XCTAssertEqual(angle(atCap.inverse * beyond), 0, accuracy: 1e-6, "no further turn after 0.15 s")
        let short = try XCTUnwrap(e.attitude(at: last + 0.05))
        let lastAttitude = try XCTUnwrap(e.attitude(at: last))
        XCTAssertEqual(angle(lastAttitude.inverse * short), 0.05, accuracy: 1e-9, "1 rad/s for 50 ms")
        XCTAssertEqual(angle(lastAttitude.inverse * atCap), 0.15, accuracy: 1e-9)
    }

    func testExtrapolationUsesTheMeanOfTheLastThreeRates() throws {
        var e = PoseExtrapolator()
        for (i, rate) in [0.0, 0.0, 3.0, 0.0, 0.0].enumerated() {
            e.add(MotionReading(timestamp: Double(i) * 0.01, attitude: simd_quatd(ix: 0, iy: 0, iz: 0, r: 1), rotationRate: SIMD3(0, 0, rate)))
        }
        let ahead = try XCTUnwrap(e.attitude(at: 0.04 + 0.1))
        XCTAssertEqual(angle(ahead), 1.0 * 0.1, accuracy: 1e-9, "(3 + 0 + 0) / 3 rad/s for 0.1 s")
    }

    func testInterpolatesBetweenReadingsAndHoldsTheFirstBeforeThem() throws {
        var e = PoseExtrapolator()
        feed(&e, rate: 2.0, from: 10)
        XCTAssertEqual(angle(try XCTUnwrap(e.attitude(at: 10.015))), 0.03, accuracy: 1e-9)
        XCTAssertEqual(angle(try XCTUnwrap(e.attitude(at: 5))), 0, accuracy: 1e-12)
        XCTAssertNil(PoseExtrapolator().attitude(at: 0), "nothing before the first reading")
    }

    func testPositionExtrapolationStopsAtOneTenthOfASecond() {
        var e = PoseExtrapolator()
        // Two poses 0.1 s apart, 0.1 m along x: 1 m/s, mixed half into the zero velocity = 0.5 m/s.
        e.arrived(timestamp: 1.0, transform: matrix_identity_float4x4)
        var moved = matrix_identity_float4x4
        moved.columns.3 = SIMD4(0.1, 0, 0, 1)
        e.arrived(timestamp: 1.1, transform: moved)
        XCTAssertEqual(e.velocity.x, 0.5, accuracy: 1e-5)
        let near = e.predict(timestamp: 1.1, transform: moved, to: 1.15)
        XCTAssertEqual(near.columns.3.x, 0.1 + 0.5 * 0.05, accuracy: 1e-5)
        let far = e.predict(timestamp: 1.1, transform: moved, to: 2.0)
        XCTAssertEqual(far.columns.3.x, 0.1 + 0.5 * 0.1, accuracy: 1e-5, "capped at 0.1 s")
        let past = e.predict(timestamp: 1.1, transform: moved, to: 1.0)
        XCTAssertEqual(past.columns.3.x, 0.1, accuracy: 1e-6, "never backwards")
    }

    func testVelocityAboveThreeMetresASecondIsIgnored() {
        var e = PoseExtrapolator()
        e.arrived(timestamp: 1.0, transform: matrix_identity_float4x4)
        var jumped = matrix_identity_float4x4
        jumped.columns.3 = SIMD4(0.7, 0, 0, 1)   // 7 m/s, mixed to 3.5 m/s
        e.arrived(timestamp: 1.1, transform: jumped)
        XCTAssertGreaterThan(simd_length(e.velocity), 3)
        let p = e.predict(timestamp: 1.1, transform: jumped, to: 1.2)
        XCTAssertEqual(p.columns.3.x, 0.7, accuracy: 1e-6, "a jump is not a walk")

        var slow = PoseExtrapolator()
        slow.arrived(timestamp: 1.0, transform: matrix_identity_float4x4)
        var walked = matrix_identity_float4x4
        walked.columns.3 = SIMD4(0.5, 0, 0, 1)   // 5 m/s, mixed to 2.5 m/s: trusted
        slow.arrived(timestamp: 1.1, transform: walked)
        XCTAssertEqual(slow.predict(timestamp: 1.1, transform: walked, to: 1.2).columns.3.x, 0.5 + 0.25, accuracy: 1e-5)
    }

    /// The device's turn about its z (out of the screen) is the camera's turn about its z: the
    /// landscape-right axis mapping keeps z.
    func testGyroTurnIsCarriedIntoCameraAxes() {
        var e = PoseExtrapolator()
        feed(&e, rate: 1.0)
        let p = e.predict(timestamp: 0.05, transform: matrix_identity_float4x4, to: 0.15)
        let q = simd_quatf(p)
        XCTAssertEqual(Double(2 * acos(min(abs(q.real), 1))), 0.1, accuracy: 1e-5)
        XCTAssertEqual(q.axis.z, 1, accuracy: 1e-4)
        // A turn about device y is a turn about camera -x.
        var e2 = PoseExtrapolator()
        for i in 0..<20 {
            let t = Double(i) / 100
            e2.add(MotionReading(timestamp: t, attitude: simd_quatd(angle: t, axis: SIMD3(0, 1, 0)), rotationRate: SIMD3(0, 1, 0)))
        }
        let q2 = simd_quatf(e2.predict(timestamp: 0.05, transform: matrix_identity_float4x4, to: 0.15))
        XCTAssertEqual(q2.axis.x, -1, accuracy: 1e-4)
    }

    /// The 3DoF world's heading is fixed at the first reading: the camera's forward then points
    /// along -z, level, whatever way the phone faced. (As first shipped the correction had the
    /// wrong sign and doubled the first heading; a review found it, 2026-12-18.)
    func testThreeDoFAttitudeIsLevelAndItsFirstHeadingIsZero() throws {
        func heading(_ m: simd_float4x4) -> Float { let f = -SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z); return atan2(-f.x, -f.z) }
        for yaw in [0.0, 0.3, -0.7, 1.2, 2.9] {
            var e = PoseExtrapolator()
            // Phone upright in landscape right, camera level: device z horizontal in the reference frame.
            let attitude = simd_quatd(angle: yaw, axis: SIMD3(0, 0, 1)) * simd_quatd(angle: .pi / 2, axis: SIMD3(0, 1, 0))
            e.add(MotionReading(timestamp: 0, attitude: attitude, rotationRate: .zero))
            let m = try XCTUnwrap(e.attitudeCameraTransform(at: 0))
            let raw = PoseExtrapolator.worldFromReference * attitude * PoseExtrapolator.cameraFromDevice.inverse
            let rawM = simd_float4x4(simd_quatf(vector: SIMD4<Float>(raw.vector)))
            let forward = -SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z)
            XCTAssertEqual(forward.y, 0, accuracy: 1e-5, "level")
            XCTAssertEqual(heading(m), 0, accuracy: 1e-4, "yaw \(yaw): the first view looks along -z")
            if abs(yaw) > 0.1 { XCTAssertGreaterThan(abs(heading(rawM)), 0.05, "the raw attitude had a heading to undo") }
            XCTAssertEqual(m.columns.3, SIMD4(0, 0, 0, 1), "3DoF: at the origin")
            // Later readings turn relative to that first heading.
            e.add(MotionReading(timestamp: 0.1, attitude: simd_quatd(angle: yaw + 0.2, axis: SIMD3(0, 0, 1)) * simd_quatd(angle: .pi / 2, axis: SIMD3(0, 1, 0)), rotationRate: .zero))
            let later = try XCTUnwrap(e.attitudeCameraTransform(at: 0.1))
            XCTAssertEqual(abs(heading(later)), 0.2, accuracy: 1e-3, "yaw \(yaw)")
        }
    }

    func testScoringAndHistoryBound() {
        var e = PoseExtrapolator()
        XCTAssertEqual(e.statusAndReset(), "no poses scored")
        feed(&e, rate: 1.0, count: 100)
        XCTAssertEqual(e.sampleCount, PoseExtrapolator.capacity)
        // Poses that follow the gyro exactly: the prediction error is zero, the raw error is the turn.
        let cameraFromDevice = simd_quatf(angle: .pi / 2, axis: SIMD3(0, 0, 1))
        for t in [0.5, 0.6] {
            let device = simd_quatf(angle: Float(t), axis: SIMD3(0, 0, 1))
            e.arrived(timestamp: t, transform: simd_float4x4(cameraFromDevice * device * cameraFromDevice.inverse))
        }
        let status = e.statusAndReset()
        XCTAssertTrue(status.hasPrefix("prediction rms 0.00 deg vs 5.73 deg unpredicted over 1 poses"), status)
        XCTAssertEqual(e.statusAndReset(), "no poses scored", "the tally resets")
    }
}
