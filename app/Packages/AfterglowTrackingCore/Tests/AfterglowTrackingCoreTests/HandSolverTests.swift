import XCTest
import simd
@testable import AfterglowTrackingCore

/// Characterisation of `HandSolver` as extracted from `HandTracker` (2026-12-16): each test pins a
/// documented rule or constant of the current behaviour so a later change shows up as a red test
/// with a reason. They describe what the solver does, not what is ideal; the plan
/// (docs/plans/hand-tracking.md) changes several of these on purpose, one per change.
final class HandSolverTests: XCTestCase {
    typealias R = Rig
    let thumb = HandGeometry.thumbTip, index = HandGeometry.indexTip

    func tipCm(_ s: TrackedHandState) -> Float { simd_distance(s.joints[thumb], s.joints[index]) * 100 }

    // MARK: placing

    func testASteadyHandIsPlacedAtThePalmSizeDepth() throws {
        let solver = HandSolver()
        let t = R.feed(solver, [R.hand()], count: 3)
        let hand = try XCTUnwrap(solver.hands(at: t).first)
        XCTAssertEqual(hand.distance, 0.455, accuracy: 0.02, "palm 5.5 cm across, 167 px at 1384 px focal length")
        XCTAssertFalse(hand.pinched)
        XCTAssertTrue(hand.joints.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite })
    }

    func testWorldJointsFollowARKitAxes() throws {
        let solver = HandSolver()
        let t = R.feed(solver, [R.hand(at: SIMD2(960 - 300, 720))], count: 2)
        let hand = try XCTUnwrap(solver.hands(at: t).first)
        XCTAssertLessThan(hand.joints[HandGeometry.indexTip].x, 0, "left of the principal point is -x")
        XCTAssertLessThan(hand.joints[HandGeometry.wrist].z, -0.3, "in front of the camera is -z")
        XCTAssertGreaterThan(hand.joints[HandGeometry.indexTip].y, hand.joints[HandGeometry.wrist].y, "fingers up in the image are +y")
    }

    func testAFarHandIsNotAcquired() {
        let solver = HandSolver()
        let t = R.feed(solver, [R.hand(scale: 0.8)], count: 3)   // a 1.1 m "hand"
        XCTAssertTrue(solver.hands(at: t).isEmpty, "acquisition refuses a hand farther than 0.8 m")
    }

    func testTheCameraPoseMovesTheHandIntoTheWorld() throws {
        let solver = HandSolver()
        var pose = matrix_identity_float4x4
        pose.columns.3 = SIMD4(1, 2, 3, 1)
        for i in 0..<3 { solver.ingest([R.hand()], frame: R.frame(1 + Double(i) * 0.05, pose: pose), detectorMs: 5) }
        let hand = try XCTUnwrap(solver.hands(at: 1.15).first)
        XCTAssertEqual(hand.joints[HandGeometry.wrist].x, 1, accuracy: 0.1)
        XCTAssertEqual(hand.joints[HandGeometry.wrist].z, 3 - 0.455, accuracy: 0.05)
    }

    // MARK: output deadband (M2b C)

    func testSubMillimetreWobbleOfAStillHandDoesNotMoveTheDrawnHand() throws {
        let solver = HandSolver()
        var t = R.feed(solver, [R.hand()], count: 20)
        var shown: [[SIMD3<Float>]] = []
        for i in 0..<20 {
            // Half a pixel either way is 0.17 mm at this depth.
            t = R.feed(solver, [R.hand(at: SIMD2(960 + (i % 2 == 0 ? 0.5 : -0.5), 720))], count: 1, from: t)
            shown.append(try XCTUnwrap(solver.hands(at: t - 0.05).first).joints)
        }
        XCTAssertTrue(shown.dropFirst().allSatisfy { $0 == shown[1] }, "inside the deadband the joints do not change")
    }

    func testAHandThatMovesIsFollowedToWithinTheDeadband() throws {
        let solver = HandSolver()
        var t = R.feed(solver, [R.hand()], count: 20)
        let before = try XCTUnwrap(solver.hands(at: t - 0.05).first).joints[HandGeometry.wrist]
        t = R.feed(solver, [R.hand(at: SIMD2(960 + 30, 720))], count: 60, from: t)   // 1 cm to the right, held
        let after = try XCTUnwrap(solver.hands(at: t - 0.05).first).joints[HandGeometry.wrist]
        XCTAssertEqual(after.x - before.x, 0.01, accuracy: 0.0012, "followed, less the deadband and the filter's residue")
    }

    // MARK: pinch

    func testAPinchStartsOnTheThirdResultAndHoldsBetweenTheDistances() throws {
        let solver = HandSolver()
        var t = R.feed(solver, [R.hand(tipGapPx: 200)], count: 2)
        for _ in 0..<2 {
            t = R.feed(solver, [R.hand(tipGapPx: 10)], count: 1, from: t)
            XCTAssertFalse(try XCTUnwrap(solver.hands(at: t).first).pinched)
        }
        t = R.feed(solver, [R.hand(tipGapPx: 10)], count: 1, from: t)
        XCTAssertTrue(try XCTUnwrap(solver.hands(at: t).first).pinched, "three results under 2 cm")
        t = R.feed(solver, [R.hand(tipGapPx: 90)], count: 6, from: t)   // about 3 cm: between the distances
        XCTAssertTrue(try XCTUnwrap(solver.hands(at: t).first).pinched)
    }

    func testWebXRAsksForFourResults() throws {
        let solver = HandSolver()
        solver.pinchStartResults = 4
        var t = R.feed(solver, [R.hand(tipGapPx: 200)], count: 2)
        t = R.feed(solver, [R.hand(tipGapPx: 55)], count: 3, from: t)   // about 1.8 cm: close, not in contact
        XCTAssertFalse(try XCTUnwrap(solver.hands(at: t).first).pinched)
        t = R.feed(solver, [R.hand(tipGapPx: 55)], count: 1, from: t)
        XCTAssertTrue(try XCTUnwrap(solver.hands(at: t).first).pinched)
    }

    /// The owner's WebXR guard (2026-11-07) asks the extra result of every close, the tips touching included. A shortcut for
    /// contact (M2b D) is held until a recorded WebXR session can judge it.
    func testWebXRAsksForFourResultsEvenWhenTheTipsTouch() throws {
        let solver = HandSolver()
        solver.pinchStartResults = 4
        var t = R.feed(solver, [R.hand(tipGapPx: 200)], count: 2)
        t = R.feed(solver, [R.hand(tipGapPx: 10)], count: 3, from: t)
        XCTAssertFalse(try XCTUnwrap(solver.hands(at: t).first).pinched)
        t = R.feed(solver, [R.hand(tipGapPx: 10)], count: 1, from: t)
        XCTAssertTrue(try XCTUnwrap(solver.hands(at: t).first).pinched)
    }

    func testAPinchReleasesAfterThreeResultsPastFourPointFiveCentimetres() throws {
        let solver = HandSolver()
        var t = R.feed(solver, [R.hand(tipGapPx: 10)], count: 4)
        XCTAssertTrue(try XCTUnwrap(solver.hands(at: t).first).pinched)
        t = R.feed(solver, [R.hand(tipGapPx: 200)], count: 2, from: t)
        XCTAssertTrue(try XCTUnwrap(solver.hands(at: t).first).pinched)
        t = R.feed(solver, [R.hand(tipGapPx: 200)], count: 1, from: t)
        XCTAssertFalse(try XCTUnwrap(solver.hands(at: t).first).pinched)
    }

    func testNoPinchStartsWithTheTipsAtTheImagesEdge() throws {
        let solver = HandSolver()
        // The index tip sits 90 px left of the hand's centre; at x = 40 it is inside the 4% (77 px) margin.
        let t = R.feed(solver, [R.hand(at: SIMD2(130, 720), tipGapPx: 10)], count: 8)
        XCTAssertFalse(try XCTUnwrap(solver.hands(at: t - 0.05).first).pinched)
        let inside = HandSolver()
        let u = R.feed(inside, [R.hand(at: SIMD2(300, 720), tipGapPx: 10)], count: 8)
        XCTAssertTrue(try XCTUnwrap(inside.hands(at: u - 0.05).first).pinched, "the same pinch away from the edge starts")
    }

    func testTwoGuessedTipsNeitherStartNorClearAPinch() throws {
        let solver = HandSolver()
        let t = R.feed(solver, [R.hand(tipGapPx: 10, tipConfidences: (0.05, 0.05))], count: 10)
        XCTAssertFalse(try XCTUnwrap(solver.hands(at: t).first).pinched, "tips under 0.15 confidence count for nothing")
    }

    func testAHiddenTipBehindASureOneStillCountsTowardsAPinch() throws {
        let solver = HandSolver()
        let t = R.feed(solver, [R.hand(tipGapPx: 10, tipConfidences: (0.9, 0.08))], count: 4)
        XCTAssertTrue(try XCTUnwrap(solver.hands(at: t).first).pinched, "a real pinch hides one tip (0.05 up, one sure)")
    }

    func testUnsureTipsHoldAHeldPinch() throws {
        let solver = HandSolver()
        var t = R.feed(solver, [R.hand(tipGapPx: 10)], count: 4)
        t = R.feed(solver, [R.hand(tipGapPx: 300, tipConfidences: (0.2, 0.2))], count: 10, from: t)
        XCTAssertTrue(try XCTUnwrap(solver.hands(at: t).first).pinched)
    }

    // MARK: grace, return and overlap

    func testAMissedHandIsKeptFor0Point6Seconds() throws {
        let solver = HandSolver()
        let t = R.feed(solver, [R.hand()], count: 4)
        let last = t - 0.05
        XCTAssertEqual(solver.hands(at: last + 0.5).count, 1)
        XCTAssertEqual(solver.hands(at: last + 0.7).count, 0)
    }

    func testAHandBackWithinFiveSecondsKeepsItsPinchIfTheTipsAreStillTogether() throws {
        let solver = HandSolver()
        var t = R.feed(solver, [R.hand(tipGapPx: 10)], count: 4)
        XCTAssertEqual(solver.hands(at: t + 1).count, 0)   // lost: the grace ran out
        t += 3
        t = R.feed(solver, [R.hand(tipGapPx: 10)], count: 1, from: t)
        XCTAssertTrue(try XCTUnwrap(solver.hands(at: t).first).pinched, "the same pinch back in view")
    }

    func testAHandBackWithinFiveSecondsReleasesTheMemoryOfAPinchIfTheTipsAreApart() throws {
        let solver = HandSolver()
        var t = R.feed(solver, [R.hand(tipGapPx: 10)], count: 4)
        XCTAssertEqual(solver.hands(at: t + 1).count, 0)
        t += 3
        t = R.feed(solver, [R.hand(tipGapPx: 200)], count: 1, from: t)
        XCTAssertFalse(try XCTUnwrap(solver.hands(at: t).first).pinched)
    }

    func testAHandBackAfterFiveSecondsStartsFresh() throws {
        let solver = HandSolver()
        var t = R.feed(solver, [R.hand(tipGapPx: 10)], count: 4)
        XCTAssertEqual(solver.hands(at: t + 1).count, 0)
        t += 6
        t = R.feed(solver, [R.hand(tipGapPx: 10)], count: 1, from: t)
        XCTAssertFalse(try XCTUnwrap(solver.hands(at: t).first).pinched, "a new hand needs its three results again")
    }

    func testAHandHiddenBehindTheOtherIsHeldWhereItWasForTwoSeconds() throws {
        let solver = HandSolver()
        let a = R.hand(at: SIMD2(940, 720), chirality: .left), b = R.hand(at: SIMD2(980, 720), chirality: .right)
        let t = R.feed(solver, [a, b], count: 4)
        let last = t - 0.05
        // Only one of them is seen from now on (at 20 Hz, as a live detector would), and they are a few centimetres apart.
        _ = R.feed(solver, [b], count: 21, from: last + 0.05)
        XCTAssertEqual(solver.hands(at: last + 1.0).count, 2, "kept past the 0.6 s grace: it is beside the other hand")
        _ = R.feed(solver, [b], count: 25, from: last + 1.05)
        XCTAssertEqual(solver.hands(at: last + 2.2).count, 1, "dropped after 2 s")
    }

    func testAHandHeldBesideTheOtherKeepsItsPlaceButNotItsPinch() throws {
        let solver = HandSolver()
        let a = R.hand(at: SIMD2(940, 720), tipGapPx: 10, chirality: .left), b = R.hand(at: SIMD2(980, 720), chirality: .right)
        let t = R.feed(solver, [a, b], count: 8)
        let last = t - 0.05
        XCTAssertTrue(solver.hands(at: last).contains { $0.pinched }, "a pinch to start with")
        let wrist = solver.hands(at: last).first { $0.pinched }!.joints[0]
        _ = R.feed(solver, [b], count: 21, from: last + 0.05)
        let held = solver.hands(at: last + 1.0)
        XCTAssertEqual(held.count, 2, "still held")
        XCTAssertFalse(held.contains { $0.pinched }, "the pinch is not carried through the hold")
        XCTAssertTrue(held.contains { simd_distance($0.joints[0], wrist) < 0.001 }, "where it was")
    }

    func testAHandHeldBesideTheOtherIsJudgedAgainFromItsTipsWhenItReturns() throws {
        let solver = HandSolver()
        let a = R.hand(at: SIMD2(940, 720), tipGapPx: 10, chirality: .left), b = R.hand(at: SIMD2(980, 720), chirality: .right)
        let t = R.feed(solver, [a, b], count: 8)
        var now = R.feed(solver, [b], count: 21, from: t)
        // Back, tips apart: open at once, not after the release debounce.
        now = R.feed(solver, [R.hand(at: SIMD2(940, 720), tipGapPx: 200, chirality: .left), b], count: 1, from: now)
        XCTAssertFalse(solver.hands(at: now).contains { $0.pinched })
    }

    func testAHandAwayFromTheOtherIsNotHeld() throws {
        let solver = HandSolver()
        let a = R.hand(at: SIMD2(400, 720), chirality: .left), b = R.hand(at: SIMD2(1500, 720), chirality: .right)
        let t = R.feed(solver, [a, b], count: 4)
        let last = t - 0.05
        _ = R.feed(solver, [b], count: 1, from: last + 1.0)
        XCTAssertEqual(solver.hands(at: last + 1.0).count, 1)
    }

    // MARK: slots

    func testTwoHandsKeepTheirSlotsWhateverTheDetectorsOrder() throws {
        let solver = HandSolver()
        let a = R.hand(at: SIMD2(500, 720), chirality: .left), b = R.hand(at: SIMD2(1400, 720), chirality: .right)
        var t = R.feed(solver, [a, b], count: 3)
        let firstWristX = try XCTUnwrap(solver.hands(at: t).first).joints[HandGeometry.wrist].x
        XCTAssertLessThan(firstWristX, 0)
        t = R.feed(solver, [b, a], count: 3, from: t)   // listed the other way round
        let states = solver.hands(at: t)
        XCTAssertEqual(states.count, 2)
        XCTAssertLessThan(states[0].joints[HandGeometry.wrist].x, 0, "slot 0 is still the left-side hand")
        XCTAssertGreaterThan(states[1].joints[HandGeometry.wrist].x, 0)
    }

    func testSlotsArePairedByTheLeastTotalDistanceNotTheFirstHandsNearest() throws {
        // Slot 0 at x 300 and slot 1 at x 900; then the hands are seen at 780 and 930. The first hand's nearest slot is slot 1
        // (120 px against 480) but the second hand is 30 px from it and 630 from slot 0: one at a time the second hand took
        // slot 0 and the slots swapped (the scorer's clasp scene); together, 480 + 30 beats 120 + 630.
        let solver = HandSolver()
        var t = R.feed(solver, [R.hand(at: SIMD2(300, 720)), R.hand(at: SIMD2(900, 720))], count: 4)
        t = R.feed(solver, [R.hand(at: SIMD2(780, 720)), R.hand(at: SIMD2(930, 720))], count: 1, from: t)   // one result: the filters have not caught up
        let states = solver.hands(at: t - 0.05)   // at the result's own time: moved on by its 10 m/s, slot 0 would be past slot 1
        XCTAssertEqual(states.count, 2)
        XCTAssertLessThan(states[0].joints[HandGeometry.wrist].x, states[1].joints[HandGeometry.wrist].x, "slot 0 kept the left hand")
    }

    func testOneHandSeenAndOneTrackedAreTheSameHandWhereverItWent() throws {
        let solver = HandSolver()
        var t = R.feed(solver, [R.hand(at: SIMD2(700, 720))], count: 3)
        t = R.feed(solver, [R.hand(at: SIMD2(1100, 720))], count: 2, from: t)   // 400 px away in 0.05 s
        XCTAssertEqual(solver.hands(at: t).count, 1, "not drawn twice")
    }

    // MARK: sanity rules

    func testAPalmThatChangesSizeByMoreThanFortyPercentIsDroppedThenTaken() throws {
        // The rule only looks at results within 0.1 s of the last accepted one, so at 60 Hz it drops
        // up to three and at the default 20 Hz it can drop only one (a finding for the plan).
        let solver = HandSolver()
        var t = R.feed(solver, [R.hand(scale: 2)], count: 8, hz: 60)
        let before = try XCTUnwrap(solver.hands(at: t - 1.0 / 60).first).distance
        for i in 0..<3 {
            t = R.feed(solver, [R.hand(scale: 3.2)], count: 1, from: t, hz: 60)   // 60% bigger
            XCTAssertEqual(try XCTUnwrap(solver.hands(at: t - 1.0 / 60).first).distance, before, accuracy: 0.01, "kept the old pose, result \(i)")
        }
        t = R.feed(solver, [R.hand(scale: 3.2)], count: 1, from: t, hz: 60)
        XCTAssertLessThan(try XCTUnwrap(solver.hands(at: t - 1.0 / 60).first).distance, before - 0.05, "the fourth is taken: the hand really changed")
    }

    func testAtTwentyHertzOnlyOneImpossibleResultCanBeDropped() throws {
        let solver = HandSolver()
        var t = R.feed(solver, [R.hand(scale: 2)], count: 4)
        let before = try XCTUnwrap(solver.hands(at: t - 0.05).first).distance
        t = R.feed(solver, [R.hand(scale: 3.2)], count: 1, from: t)
        XCTAssertEqual(try XCTUnwrap(solver.hands(at: t - 0.05).first).distance, before, accuracy: 0.01)
        t = R.feed(solver, [R.hand(scale: 3.2)], count: 1, from: t)   // 0.1 s after the last accepted result
        XCTAssertLessThan(try XCTUnwrap(solver.hands(at: t - 0.05).first).distance, before - 0.05, "the 0.1 s window has passed, so it is taken")
    }

    func testAWristOnTheFingersSideIsPutBack() throws {
        let solver = HandSolver()
        var t = R.feed(solver, [R.hand()], count: 4)
        let steady = try XCTUnwrap(solver.hands(at: t - 0.05).first).joints[HandGeometry.wrist]
        // Vision puts the wrist above the fingertips for one result.
        t = R.feed(solver, [R.hand(wristOffsetUnits: SIMD2(0, -120))], count: 1, from: t)
        let after = try XCTUnwrap(solver.hands(at: t - 0.05).first).joints[HandGeometry.wrist]
        XCTAssertLessThan(simd_distance(steady, after), 0.03, "the wrist stayed under the palm")
    }

    // MARK: scale-free pinch (M2 fix 4)

    /// The rig's hand with the picture squeezed to `width` of its width about the palm's centre: the hand turned about its long axis.
    private func squeezed(_ hand: RawHand, to width: Float) -> RawHand {
        var hand = hand
        let cx = HandGeometry.palm.reduce(Float(0)) { $0 + hand.landmarks[$1].x } / Float(HandGeometry.palm.count)
        hand.landmarks = hand.landmarks.map { SIMD2(cx + ($0.x - cx) * width, $0.y) }
        return hand
    }

    func testAHandTurnedToTheSideReadsTheSameRatioOfTipsToKnucklesWithNoDepth() throws {
        for (gap, expected) in [(Float(40), true), (Float(70), false)] {
            for width in [Float(1), 0.6, 0.45] {
                let solver = HandSolver()
                let t = R.feed(solver, [squeezed(R.hand(tipGapPx: gap), to: width)], count: 6)
                XCTAssertEqual(try XCTUnwrap(solver.hands(at: t - 0.05).first).pinched, expected, "gap \(gap) px, \(width) of the width")
            }
        }
    }

    func testTheSamePinchOnAHandHalfAgainAsBigIsStillAPinch() throws {
        for scale in [Float(2), 3] {
            let solver = HandSolver()
            let t = R.feed(solver, [R.hand(scale: scale, tipGapPx: 20 * scale)], count: 6)
            XCTAssertTrue(try XCTUnwrap(solver.hands(at: t - 0.05).first).pinched, "scale \(scale)")
            let open = HandSolver()
            let u = R.feed(open, [R.hand(scale: scale, tipGapPx: 45 * scale)], count: 6)
            XCTAssertFalse(try XCTUnwrap(open.hands(at: u - 0.05).first).pinched, "scale \(scale), open")
        }
    }

    // MARK: handedness

    func testHandednessIsTakenAtOnceThenBlendedByATenth() throws {
        let solver = HandSolver()
        var t = R.feed(solver, [R.hand(chirality: .right)], count: 2)
        XCTAssertEqual(try XCTUnwrap(solver.hands(at: t).first).handedness, 1, accuracy: 1e-4)
        t = R.feed(solver, [R.hand(chirality: .left)], count: 1, from: t)
        XCTAssertEqual(try XCTUnwrap(solver.hands(at: t).first).handedness, 0.9, accuracy: 1e-4)
    }

    func testHandednessNeedsSevenOppositeResultsToFlip() throws {
        let solver = HandSolver()
        var t = R.feed(solver, [R.hand(chirality: .right)], count: 2)
        t = R.feed(solver, [R.hand(chirality: .left)], count: 6, from: t)
        XCTAssertTrue(try XCTUnwrap(solver.hands(at: t).first).isRight)
        t = R.feed(solver, [R.hand(chirality: .left)], count: 1, from: t)
        XCTAssertFalse(try XCTUnwrap(solver.hands(at: t).first).isRight)
    }

    func testTwoHandsBothCalledRightAreOrderedByWhereTheyAre() throws {
        let solver = HandSolver()
        let t = R.feed(solver, [R.hand(at: SIMD2(500, 720), chirality: .right), R.hand(at: SIMD2(1400, 720), chirality: .right)], count: 3)
        let states = solver.hands(at: t - 0.05).sorted { $0.joints[HandGeometry.wrist].x < $1.joints[HandGeometry.wrist].x }
        XCTAssertEqual(states.count, 2)
        XCTAssertFalse(states[0].isRight, "the one further left cannot also be the right hand")
        XCTAssertTrue(states[1].isRight)
    }

    func testTwoHandsBothCalledLeftAreOrderedByWhereTheyAre() throws {
        let solver = HandSolver()
        let t = R.feed(solver, [R.hand(at: SIMD2(500, 720), chirality: .left), R.hand(at: SIMD2(1400, 720), chirality: .left)], count: 3)
        let states = solver.hands(at: t - 0.05).sorted { $0.joints[HandGeometry.wrist].x < $1.joints[HandGeometry.wrist].x }
        XCTAssertEqual(states.count, 2)
        XCTAssertFalse(states[0].isRight, "the one further left stays the left hand")
        XCTAssertTrue(states[1].isRight, "the one further right cannot also be the left hand")
    }

    func testTwoHandsAtExactlyTheMiddleAreStillOrdered() throws {
        let solver = HandSolver()
        let t = R.feed(solver, [R.hand(at: SIMD2(500, 720), chirality: .unknown), R.hand(at: SIMD2(1400, 720), chirality: .unknown)], count: 3)
        let states = solver.hands(at: t - 0.05).sorted { $0.joints[HandGeometry.wrist].x < $1.joints[HandGeometry.wrist].x }
        XCTAssertEqual(states.count, 2)
        XCTAssertFalse(states[0].isRight)
        XCTAssertTrue(states[1].isRight)
    }

    func testHandsTooCloseTogetherAreNotOrderedBySide() throws {
        let solver = HandSolver()
        let t = R.feed(solver, [R.hand(at: SIMD2(900, 720), chirality: .right), R.hand(at: SIMD2(1000, 720), chirality: .right)], count: 3)
        XCTAssertTrue(solver.hands(at: t - 0.05).allSatisfy(\.isRight), "3 cm apart: clasped or crossed, where left and right says nothing")
    }

    func testAnUnknownChiralityLeavesHandednessAlone() throws {
        let solver = HandSolver()
        var t = R.feed(solver, [R.hand(chirality: .left)], count: 2)
        t = R.feed(solver, [R.hand(chirality: .unknown)], count: 10, from: t)
        XCTAssertEqual(try XCTUnwrap(solver.hands(at: t).first).handedness, 0, accuracy: 1e-4)
    }

    // MARK: depth

    func testSceneDepthPlacesTheHandWhereTheDepthMapSawIt() throws {
        let solver = HandSolver()
        var now = 1.0
        for _ in 0..<3 {
            solver.ingest([R.hand()], frame: R.frame(now, depth: FlatDepth(near: nil, median: 0.35)), detectorMs: 5)
            now += 0.05
        }
        let hand = try XCTUnwrap(solver.hands(at: now).first)
        XCTAssertEqual(hand.distance, 0.36, accuracy: 0.01, "the median depth plus 1 cm from the skin to the joints")
    }

    func testADepthOutsideTwentyCentimetresToAMetreIsIgnored() throws {
        let solver = HandSolver()
        var now = 1.0
        for _ in 0..<3 {
            solver.ingest([R.hand()], frame: R.frame(now, depth: FlatDepth(near: nil, median: 1.4)), detectorMs: 5)
            now += 0.05
        }
        XCTAssertEqual(try XCTUnwrap(solver.hands(at: now).first).distance, 0.455, accuracy: 0.02)
    }

    func testAMeasuredDepthTeachesThePalmSizeSlowly() throws {
        let solver = HandSolver()
        // The depth map says 0.45 m while the default palm size says the hand is 0.455 m: nothing to learn.
        // With the map saying 0.40 m (a bigger hand than 5.5 cm) the size rises by 0.5% of the gap each result.
        var now = 1.0
        for _ in 0..<60 {
            solver.ingest([R.hand()], frame: R.frame(now, depth: FlatDepth(near: nil, median: 0.40)), detectorMs: 5)
            now += 0.05
        }
        let later = try XCTUnwrap(solver.hands(at: now).first).distance
        XCTAssertEqual(later, 0.41, accuracy: 0.01, "still placed by the measured depth")
    }

    func testNoPinchStartsOnAnEdgeOnPalm() throws {
        // A palm seen big at 0.4 m, foreshortened 12% a result (a sudden change would be dropped as
        // impossible); under 40% of its seen size it is edge-on, and the tips closing then start nothing.
        let solver = HandSolver()
        let depth = FlatDepth(near: nil, median: 0.4)
        var now = 1.0
        for _ in 0..<20 { solver.ingest([R.hand(scale: 2)], frame: R.frame(now, depth: depth), detectorMs: 5); now += 0.05 }
        var scale: Float = 2
        for k in 0..<14 {
            scale *= 0.88
            solver.ingest([R.hand(scale: scale, tipGapPx: k < 9 ? 200 : 10)], frame: R.frame(now, depth: depth), detectorMs: 5)
            now += 0.05
        }
        XCTAssertFalse(try XCTUnwrap(solver.hands(at: now - 0.05).first).pinched)
    }

    func testTheSameClosingTipsStartAPinchOnAnOpenPalm() throws {
        let solver = HandSolver()
        let depth = FlatDepth(near: nil, median: 0.4)
        var now = 1.0
        for _ in 0..<20 { solver.ingest([R.hand(scale: 2)], frame: R.frame(now, depth: depth), detectorMs: 5); now += 0.05 }
        for _ in 0..<4 { solver.ingest([R.hand(scale: 2, tipGapPx: 10)], frame: R.frame(now, depth: depth), detectorMs: 5); now += 0.05 }
        XCTAssertTrue(try XCTUnwrap(solver.hands(at: now - 0.05).first).pinched)
    }

    // MARK: prediction

    func testResultsAreMovedOnBySpeedForUpTo0Point15Seconds() throws {
        let solver = HandSolver()
        var t = 1.0
        for i in 0..<6 {
            solver.ingest([R.hand(at: SIMD2(700 + Float(i) * 20, 720))], frame: R.frame(t), detectorMs: 5)
            t += 0.05
        }
        let last = t - 0.05
        let at0 = try XCTUnwrap(solver.hands(at: last).first).joints[HandGeometry.wrist]
        let at100 = try XCTUnwrap(solver.hands(at: last + 0.1).first).joints[HandGeometry.wrist]
        let at300 = try XCTUnwrap(solver.hands(at: last + 0.3).first).joints[HandGeometry.wrist]
        let capped = try XCTUnwrap(solver.hands(at: last + 0.15).first).joints[HandGeometry.wrist]
        XCTAssertGreaterThan(at100.x, at0.x, "moving right in the image moves on")
        XCTAssertEqual(at300.x, capped.x, accuracy: 1e-5, "the prediction stops at 0.15 s")
    }

    // MARK: whole-stream properties

    func testTheSameStreamGivesTheSameResultsBitForBit() throws {
        func run() -> [[SIMD3<Float>]] {
            let solver = HandSolver()
            var out: [[SIMD3<Float>]] = []
            var t = 1.0
            for i in 0..<120 {
                let x = 960 + 300 * sin(Float(i) * 0.1)
                let gap: Float = i % 40 < 15 ? 10 : 200
                solver.ingest([R.hand(at: SIMD2(x, 720), tipGapPx: gap)], frame: R.frame(t), detectorMs: 5)
                out.append(solver.hands(at: t).flatMap { $0.joints })
                t += 0.05
            }
            return out
        }
        XCTAssertEqual(run(), run())
    }

    func testNothingGoesNaNAcrossAJitteryStreamWithDropoutsAndFlips() throws {
        let solver = HandSolver()
        var seed: UInt32 = 12345
        func next() -> Float { seed = seed &* 1664525 &+ 1013904223; return Float(seed >> 8) / Float(1 << 24) }
        var t = 1.0
        for i in 0..<400 {
            var hands: [RawHand] = []
            if i % 17 != 0 {
                hands.append(R.hand(at: SIMD2(700 + next() * 500, 600 + next() * 250), scale: 1.8 + next() * 0.6, tipGapPx: next() * 220,
                                    chirality: next() > 0.5 ? .right : .left, confidence: 0.4 + next() * 0.6))
            }
            if i % 3 == 0 { hands.append(R.hand(at: SIMD2(300 + next() * 300, 700), chirality: .left)) }
            solver.ingest(hands, frame: R.frame(t), detectorMs: 5)
            for s in solver.hands(at: t) {
                XCTAssertTrue(s.joints.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }, "result \(i)")
                XCTAssertTrue(s.distance.isFinite && s.handedness.isFinite)
            }
            XCTAssertLessThanOrEqual(solver.hands(at: t).count, 2)
            t += 0.05
        }
    }

    func testTheStatsLineIsLoggedEveryFiveSeconds() throws {
        var lines: [String] = []
        let solver = HandSolver(log: { lines.append($0) })
        R.feed(solver, [R.hand()], count: 130)   // 6.5 s at 20 Hz
        XCTAssertTrue(lines.contains { $0.hasPrefix("[Hands]") && $0.contains("images/s") })
        XCTAssertTrue(lines.contains { $0.contains("pinches") })
    }
}
