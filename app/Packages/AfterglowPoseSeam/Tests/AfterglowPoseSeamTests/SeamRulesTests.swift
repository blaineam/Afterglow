// The floor rule, the source choice, the pixel layout rule, the IMU pairing and the handover.
import XCTest
import simd
@testable import AfterglowPoseSeam

final class FloorChoiceTests: XCTestCase {
    typealias P = FloorChoice.Plane
    func level(_ y: Float, _ w: Float, _ d: Float, _ c: String = "surface") -> P { P(centreY: y, width: w, depth: d, isHorizontal: true, classification: c) }

    /// Plan M1: the preference order. A labelled floor of at least 0.3 m2 beats a lower, larger
    /// unlabelled plane; the largest labelled one wins over a lower labelled one.
    func testLabelledFloorWinsThenLargestLabelled() throws {
        let head: Float = 1.6
        let r = try XCTUnwrap(FloorChoice.fromPlanes([level(-0.2, 3, 3), level(0.05, 0.6, 0.6, "floor"), level(0, 1, 1, "floor")], headY: head))
        XCTAssertEqual(r.y, 0)
        XCTAssertEqual(r.reason, .labelledFloor(area: 1))
        // Under 0.3 m2 a labelled floor does not count; the large unlabelled plane does.
        let s = try XCTUnwrap(FloorChoice.fromPlanes([level(-0.2, 3, 3), level(0.05, 0.5, 0.5, "floor")], headY: head))
        XCTAssertEqual(s.y, -0.2)
        XCTAssertEqual(s.reason, .lowestLargeLevelPlane)
    }

    func testFallbackIsTheLowestLargeLevelPlaneWellBelowTheHeadAndNeverATableOrSeat() throws {
        let head: Float = 1.2
        // A table 0.8 m below the head is too close; a seat and a small plane do not count.
        XCTAssertNil(FloorChoice.fromPlanes([level(0.4, 2, 2), level(-0.5, 2, 2, "table"), level(-0.5, 2, 2, "seat"), level(-0.5, 0.9, 1)], headY: head))
        let r = try XCTUnwrap(FloorChoice.fromPlanes([level(0.2, 1, 1), level(-0.1, 2, 2), level(0.25, 1, 1.5)], headY: head))
        XCTAssertEqual(r.y, -0.1, "lowest of the qualifying ones")
    }

    func testCeilingsWallsAndPlanesNearTheHeadAreNeverTheFloor() {
        let wall = P(centreY: -1, width: 3, depth: 3, isHorizontal: false, classification: "floor")
        XCTAssertNil(FloorChoice.fromPlanes([level(-1, 3, 3, "ceiling"), wall, level(1.4, 3, 3, "floor")], headY: 1.6))
    }

    func testRayEstimatesAreKeptTenSecondsAndMustBeWellBelowTheHead() {
        var rays: [(y: Float, time: Double)] = [(-0.5, 0), (0.95, 5), (0.2, 6)]
        XCTAssertEqual(FloorChoice.fromRays(&rays, headY: 1.6, now: 10), -0.5, "exactly ten seconds old is kept")
        XCTAssertEqual(FloorChoice.fromRays(&rays, headY: 1.6, now: 10.5), 0.2, "older than ten seconds is dropped; 0.95 is only 0.65 m below")
        XCTAssertEqual(rays.count, 2)
        var none: [(y: Float, time: Double)] = [(1.0, 0)]
        XCTAssertNil(FloorChoice.fromRays(&none, headY: 1.6, now: 1))
    }
}

final class SourceChoiceTests: XCTestCase {
    /// ARKit stays the default and the DoF setting behaves exactly as before.
    func testDefaultIsARKitAndOnlyTheLaunchOptionSelectsTheOwnTracker() {
        XCTAssertEqual(PoseSourceKind.resolve(requested: nil, degreesOfFreedom: 6), .arkit)
        XCTAssertEqual(PoseSourceKind.resolve(requested: nil, degreesOfFreedom: 3), .ultraWide3DoF)
        XCTAssertEqual(PoseSourceKind.resolve(requested: 0, degreesOfFreedom: 6), .arkit)
        XCTAssertEqual(PoseSourceKind.resolve(requested: 1, degreesOfFreedom: 6), .arkit, "only 2 selects anything")
        XCTAssertEqual(PoseSourceKind.resolve(requested: 7, degreesOfFreedom: 3), .ultraWide3DoF)
        XCTAssertEqual(PoseSourceKind.resolve(requested: 2, degreesOfFreedom: 6), .vio)
        XCTAssertEqual(PoseSourceKind.resolve(requested: 2, degreesOfFreedom: 3), .vio, "forced DoF swaps keep the tracker")
    }

    /// The Settings switch (off by default) selects the own tracker; off, nothing changes.
    func testTheSwitchSelectsTheOwnTrackerAndOffChangesNothing() {
        for dof in [3, 6] {
            for requested in [nil, 0, 1, 7] as [Int?] {
                XCTAssertEqual(PoseSourceKind.resolve(requested: requested, degreesOfFreedom: dof, ownTracker: false),
                               PoseSourceKind.resolve(requested: requested, degreesOfFreedom: dof))
                XCTAssertEqual(PoseSourceKind.resolve(requested: requested, degreesOfFreedom: dof, ownTracker: true), .vio)
            }
            XCTAssertEqual(PoseSourceKind.resolve(requested: 2, degreesOfFreedom: dof, ownTracker: false), .vio, "the developer option still works")
        }
    }

    func testCameraFallsBackToTheWideWithoutAnUltraWide() {
        XCTAssertEqual(TrackerCamera.choose(hasUltraWide: true, hasWide: true), .ultraWide)
        XCTAssertEqual(TrackerCamera.choose(hasUltraWide: false, hasWide: true), .wide)
        XCTAssertNil(TrackerCamera.choose(hasUltraWide: false, hasWide: false))
    }

    func testThermalMapping() {
        XCTAssertEqual((-1...4).map(ThermalLevel.core(fromPlatform:)), [0, 0, 1, 2, 3, 3])
    }

    func testDisplayFallsBackToAttitudeUnlessTheCoreIsGood() {
        XCTAssertEqual(VioDisplay.choose(health: .good), .core6DoF)
        for h in [TrackerHealth.initialising, .degraded, .lost] { XCTAssertEqual(VioDisplay.choose(health: h), .attitude3DoF) }
    }
}

final class PixelLayoutTests: XCTestCase {
    func testTheFourFormats() {
        XCTAssertEqual(PixelLayout(pixelFormat: 0x3432_3076), PixelLayout(tenBit: false, videoRange: true), "420v")
        XCTAssertEqual(PixelLayout(pixelFormat: 0x3432_3066), PixelLayout(tenBit: false, videoRange: false), "420f")
        XCTAssertEqual(PixelLayout(pixelFormat: 0x7834_3230), PixelLayout(tenBit: true, videoRange: true), "x420")
        XCTAssertEqual(PixelLayout(pixelFormat: 0x7866_3230), PixelLayout(tenBit: true, videoRange: false), "xf20")
        XCTAssertEqual(PixelLayout.name(PixelLayout.yuv420v10), "x420")
        XCTAssertEqual(PixelLayout.name(0x0102_0304), "?")
    }
}

final class ImuPairerTests: XCTestCase {
    func testGyroIsPairedWithTheAccelerometerInterpolatedToItsStamp() {
        var p = ImuPairer()
        XCTAssertEqual(p.addGyro(tNs: 5, rate: SIMD3(9, 9, 9)), [])
        XCTAssertEqual(p.droppedBeforeAccel, 1)
        XCTAssertEqual(p.addAccel(tNs: 10, specificForce: SIMD3(0, 0, 10)), [])
        XCTAssertEqual(p.addGyro(tNs: 12, rate: SIMD3(1, 0, 0)), [])
        XCTAssertEqual(p.addGyro(tNs: 15, rate: SIMD3(2, 0, 0)), [])
        XCTAssertEqual(p.addGyro(tNs: 25, rate: SIMD3(3, 0, 0)), [])
        let out = p.addAccel(tNs: 20, specificForce: SIMD3(0, 0, 20))
        XCTAssertEqual(out, [PairedImuSample(tNs: 12, gyro: SIMD3(1, 0, 0), accel: SIMD3(0, 0, 12)),
                             PairedImuSample(tNs: 15, gyro: SIMD3(2, 0, 0), accel: SIMD3(0, 0, 15))])
        XCTAssertEqual(p.addAccel(tNs: 30, specificForce: SIMD3(0, 0, 0)), [PairedImuSample(tNs: 25, gyro: SIMD3(3, 0, 0), accel: SIMD3(0, 0, 10))])
        XCTAssertEqual(p.addGyro(tNs: 30, rate: SIMD3(4, 0, 0)), [PairedImuSample(tNs: 30, gyro: SIMD3(4, 0, 0), accel: .zero)], "same stamp pairs at once")
    }

    func testOutOfOrderAndOverflowAreDroppedAndCounted() {
        var p = ImuPairer(capacity: 2)
        _ = p.addAccel(tNs: 0, specificForce: .zero)
        for t in [1, 2, 3, 3, 2] as [Int64] { _ = p.addGyro(tNs: t, rate: .zero) }
        XCTAssertEqual(p.droppedOutOfOrder, 2)
        XCTAssertEqual(p.droppedOverflow, 1)
        XCTAssertEqual(p.addAccel(tNs: 10, specificForce: .zero).map(\.tNs), [2, 3])
        XCTAssertEqual(p.addAccel(tNs: 10, specificForce: .zero), [])
        XCTAssertEqual(p.droppedOutOfOrder, 3)
    }

    /// The two streams are delivered separately: an accelerometer reading stamped after a gyro
    /// reading may arrive first. With 100 Hz accelerometer and 200 Hz gyro, the accelerometer
    /// always delivered one reading ahead, every gyro reading must still be paired, none
    /// silently lost (the first pairer dropped every one of them without a count).
    func testGyroDeliveredAfterALaterAccelerometerReadingIsStillPaired() {
        var p = ImuPairer()
        var out: [PairedImuSample] = []
        let accelT = (0..<101).map { Int64($0) * 10_000_000 }, gyroT = (0..<200).map { Int64($0) * 5_000_000 + 2_500_000 }
        func f(_ t: Int64) -> SIMD3<Double> { SIMD3(0, 0, Double(t) * 1e-9) }
        // Delivery order: accelerometer k+1 before every gyro reading stamped before it.
        var gi = 0
        for (k, ta) in accelT.enumerated() {
            out += p.addAccel(tNs: ta, specificForce: f(ta))
            let upTo = k == 0 ? Int64.min : accelT[k - 1] + 10_000_000
            while gi < gyroT.count && gyroT[gi] < upTo { out += p.addGyro(tNs: gyroT[gi], rate: SIMD3(1, 0, 0)); gi += 1 }
        }
        while gi < gyroT.count { out += p.addGyro(tNs: gyroT[gi], rate: SIMD3(1, 0, 0)); gi += 1 }
        XCTAssertEqual(out.count, 200, "every gyro reading paired")
        XCTAssertEqual(out.map(\.tNs), gyroT)
        for s in out { XCTAssertEqual(s.accel.z, Double(s.tNs) * 1e-9, accuracy: 1e-12, "interpolated to its own stamp") }
        XCTAssertEqual(p.droppedLate + p.droppedOverflow + p.droppedOutOfOrder + p.droppedBeforeAccel, 0)
        XCTAssertGreaterThan(p.pairedLate, 0)
    }

    /// Later than the whole history: dropped, and counted.
    func testGyroOlderThanTheHistoryIsCounted() {
        var p = ImuPairer(accelHistory: 2)
        for t in [0, 10, 20, 30] as [Int64] { _ = p.addAccel(tNs: t, specificForce: .zero) }
        XCTAssertEqual(p.addGyro(tNs: 15, rate: .zero), [])
        XCTAssertEqual(p.droppedLate, 1)
        XCTAssertEqual(p.addGyro(tNs: 25, rate: .zero).count, 1)
    }

    func testPlatformConventions() {
        // Lying screen-up at rest, CoreMotion's accelerometer reads z = -1 g; the core wants +g up.
        XCTAssertEqual(PlatformConvention.specificForce(fromAccelerometerG: SIMD3(0, 0, -1)), SIMD3(0, 0, 9.80665))
        XCTAssertEqual(PlatformConvention.nanoseconds(12345.678901234), 12_345_678_901_234)
        XCTAssertEqual(PlatformConvention.seconds(1_500_000_000), 1.5)
    }
}

final class PoseHandoverTests: XCTestCase {
    func pose(yaw: Float, at p: SIMD3<Float>) -> simd_float4x4 {
        var m = simd_float4x4(simd_quatf(angle: yaw, axis: SIMD3(0, 1, 0)))
        m.columns.3 = SIMD4(p, 1)
        return m
    }

    func testTheShownPoseStaysPutAcrossAChangeAndThenFollowsTheNewEstimate() {
        var h = PoseHandover()
        let a = pose(yaw: 0.3, at: .zero)
        XCTAssertEqual(h.show(a, from: .attitude3DoF), a, "the first estimate is shown as it is")
        // The core comes in with another heading and origin.
        let b = pose(yaw: -1.0, at: SIMD3(2, 1.5, -3))
        let shown = h.show(b, from: .core6DoF)
        XCTAssertEqual(h.handovers, 1)
        XCTAssertEqual(PoseHandover.heading(shown), 0.3, accuracy: 1e-5)
        XCTAssertLessThan(simd_length(shown.columns.3 - a.columns.3), 1e-5)
        // The core then moves 10 cm along its own forward and turns 0.2 rad: the shown pose does the same.
        var c = pose(yaw: -0.8, at: .zero)
        c.columns.3 = SIMD4(SIMD3(2, 1.5, -3) + simd_quatf(angle: -1.0, axis: SIMD3(0, 1, 0)).act(SIMD3(0, 0, -0.1)), 1)
        let next = h.show(c, from: .core6DoF)
        XCTAssertEqual(PoseHandover.heading(next), 0.5, accuracy: 1e-5)
        let expected = simd_quatf(angle: 0.3, axis: SIMD3(0, 1, 0)).act(SIMD3(0, 0, -0.1))
        XCTAssertLessThan(simd_length(SIMD3(next.columns.3.x, next.columns.3.y, next.columns.3.z) - expected), 1e-5)
        // Back to the attitude: again no jump.
        let back = h.show(pose(yaw: 2.0, at: .zero), from: .attitude3DoF)
        XCTAssertEqual(PoseHandover.heading(back), 0.5, accuracy: 1e-5)
        XCTAssertLessThan(simd_length(back.columns.3 - next.columns.3), 1e-5)
        XCTAssertEqual(h.handovers, 2)
    }
}

/// Since stage C: the display decision has hysteresis, the capture queue's reader does not move
/// the handover, and the render thread carries a published snapshot instead of calling the core.
final class DisplayGateAndSnapshotTests: XCTestCase {
    /// Health flickering good/degraded every few frames (the edge of an honesty check) does not
    /// swap the shown pose: 6DoF only after a second of unbroken good, 3DoF again after a quarter
    /// second of unbroken not-good, at once on lost.
    func testFlickeringHealthDoesNotSwapTheShownPose() {
        var g = VioDisplayGate()
        var t = 0.0
        // 3 s of good/degraded alternating every 3 frames at 30 Hz: never 6DoF.
        for k in 0..<90 {
            XCTAssertEqual(g.update(health: (k / 3) % 2 == 0 ? .good : .degraded, at: t), .attitude3DoF)
            t += 1.0 / 30
        }
        XCTAssertEqual(g.changes, 0)
        // Good without a break: 6DoF after one second, not before.
        let start = t
        var entered: Double?
        for _ in 0..<45 {
            if g.update(health: .good, at: t) == .core6DoF, entered == nil { entered = t }
            t += 1.0 / 30
        }
        XCTAssertNotNil(entered)
        XCTAssertGreaterThanOrEqual(entered! - start, VioDisplayGate.enterS - 1e-9)
        XCTAssertLessThan(entered! - start, VioDisplayGate.enterS + 0.05)
        // Short dips of degraded (under a quarter second) keep 6DoF.
        for k in 0..<60 {
            XCTAssertEqual(g.update(health: k % 6 < 2 ? .degraded : .good, at: t), .core6DoF)
            t += 1.0 / 30
        }
        // Lost: 3DoF at once.
        XCTAssertEqual(g.update(health: .lost, at: t), .attitude3DoF)
        XCTAssertEqual(g.changes, 2)
        // Degraded for long enough leaves too.
        var h = VioDisplayGate()
        for _ in 0..<40 { h.update(health: .good, at: t); t += 1.0 / 30 }
        XCTAssertEqual(h.display, .core6DoF)
        for _ in 0..<5 { h.update(health: .degraded, at: t); t += 1.0 / 30 }
        XCTAssertEqual(h.display, .core6DoF, "0.13 s is not long enough")
        for _ in 0..<5 { h.update(health: .degraded, at: t); t += 1.0 / 30 }
        XCTAssertEqual(h.display, .attitude3DoF)
    }

    /// The capture queue reads the shown pose without moving the handover: a change seen only
    /// there must not re-anchor what the render thread shows.
    func testPreviewDoesNotMoveTheHandover() {
        var h = PoseHandover()
        var a = simd_float4x4(simd_quatf(angle: 0.3, axis: SIMD3(0, 1, 0))); a.columns.3 = SIMD4(0.1, 1.6, 0, 1)
        _ = h.show(a, from: .attitude3DoF)
        var b = simd_float4x4(simd_quatf(angle: -1, axis: SIMD3(0, 1, 0))); b.columns.3 = SIMD4(2, 1.5, -3, 1)
        let previewed = h.preview(b, from: .core6DoF)
        XCTAssertEqual(h.handovers, 0)
        XCTAssertEqual(h.shownSource, .attitude3DoF)
        XCTAssertEqual(h.show(b, from: .core6DoF), previewed, "the same answer once the render thread shows it")
        XCTAssertEqual(h.handovers, 1)
    }

    /// The snapshot is carried to the display time by the camera's own turn and the velocity
    /// (capped at 0.1 s either way, and not at all at an untrusted speed).
    func testSnapshotIsCarriedByTheTurnAndTheVelocity() {
        var m = simd_float4x4(simd_quatf(angle: 0.5, axis: SIMD3(0, 1, 0))); m.columns.3 = SIMD4(1, 1.5, -2, 1)
        let s = VioSnapshot(tNs: 1_000_000_000, cameraTransform: m, health: .good, velocity: SIMD3(0.2, 0, -0.1))
        // 40 ms later, the attitude turned by 0.1 rad about the vertical.
        let a0 = simd_float4x4(simd_quatf(angle: 2.0, axis: SIMD3(0, 1, 0))), a1 = simd_float4x4(simd_quatf(angle: 2.1, axis: SIMD3(0, 1, 0)))
        let out = s.transform(at: 1_040_000_000, cameraTurn: VioSnapshot.cameraTurn(from: a0, to: a1))
        XCTAssertEqual(PoseHandover.heading(out), PoseHandover.heading(m) + 0.1, accuracy: 1e-4)
        XCTAssertLessThan(simd_length(SIMD3(out.columns.3.x, out.columns.3.y, out.columns.3.z) - SIMD3(1.008, 1.5, -2.004)), 1e-5)
        // Half a second later: the position moves 0.1 s worth only.
        let far = s.transform(at: 1_500_000_000, cameraTurn: nil)
        XCTAssertLessThan(simd_length(SIMD3(far.columns.3.x, far.columns.3.y, far.columns.3.z) - SIMD3(1.02, 1.5, -2.01)), 1e-5)
        XCTAssertEqual(PoseHandover.heading(far), PoseHandover.heading(m), accuracy: 1e-5)
        // A runaway velocity is not extrapolated.
        let fast = VioSnapshot(tNs: 0, cameraTransform: m, health: .good, velocity: SIMD3(10, 0, 0)).transform(at: 50_000_000, cameraTurn: nil)
        XCTAssertEqual(fast.columns.3, m.columns.3)
    }
}
