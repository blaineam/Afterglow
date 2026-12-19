import XCTest
@testable import AfterglowTrackingCore

/// The pinch detector's rules as they are (2026-12-16): 2 cm to close for three results, 4.5 cm to
/// open for three, a start's count waiting through a few unclear results, guessed tips holding.
final class PinchDetectorTests: XCTestCase {
    func testStartsOnlyAfterThreeResultsUnderTwoCentimetres() {
        var d = Clocked()
        XCTAssertFalse(d.update(tipDistance: 0.01))
        XCTAssertFalse(d.update(tipDistance: 0.01))
        XCTAssertTrue(d.update(tipDistance: 0.01))
    }

    func testBetweenTheDistancesDoesNotStartOrRelease() {
        var d = Clocked()
        for _ in 0..<10 { XCTAssertFalse(d.update(tipDistance: 0.03)) }
        for _ in 0..<3 { d.update(tipDistance: 0.01) }
        XCTAssertTrue(d.isPinched)
        for _ in 0..<10 { XCTAssertTrue(d.update(tipDistance: 0.03)) }
    }

    func testReleaseNeedsThreeResultsPastFourPointFiveCentimetres() {
        var d = Clocked()
        for _ in 0..<3 { d.update(tipDistance: 0.01) }
        XCTAssertTrue(d.update(tipDistance: 0.06))
        XCTAssertTrue(d.update(tipDistance: 0.06))
        XCTAssertFalse(d.update(tipDistance: 0.06))
    }

    func testOneCloseResultResetsTheReleaseCount() {
        var d = Clocked()
        for _ in 0..<3 { d.update(tipDistance: 0.01) }
        d.update(tipDistance: 0.06); d.update(tipDistance: 0.06)
        d.update(tipDistance: 0.03)
        XCTAssertTrue(d.update(tipDistance: 0.06))
        XCTAssertTrue(d.update(tipDistance: 0.06))
        XCTAssertFalse(d.update(tipDistance: 0.06))
    }

    func testAStartWaitsThroughFourUnclearResultsButNotFive() {
        var d = Clocked()
        d.update(tipDistance: 0.01); d.update(tipDistance: 0.01)
        for _ in 0..<4 { d.update(tipDistance: 0.03) }
        XCTAssertTrue(d.update(tipDistance: 0.01), "the count of 2 survived four results between the distances")
        var e = Clocked()
        e.update(tipDistance: 0.01); e.update(tipDistance: 0.01)
        for _ in 0..<5 { e.update(tipDistance: 0.03) }
        XCTAssertFalse(e.update(tipDistance: 0.01), "five results cleared it")
    }

    func testAnUnsureTipHoldsAHeldPinch() {
        var d = Clocked()
        for _ in 0..<3 { d.update(tipDistance: 0.01) }
        for _ in 0..<10 { XCTAssertTrue(d.update(tipDistance: 0.2, tipsSure: false)) }
    }

    func testStartIsBlockedWhenNotAllowedAndCountsClear() {
        var d = Clocked()
        d.update(tipDistance: 0.01); d.update(tipDistance: 0.01)
        XCTAssertFalse(d.update(tipDistance: 0.01, allowStart: false))
        XCTAssertFalse(d.update(tipDistance: 0.01), "the count started again from zero")
    }

    func testResumeKeepsAPinchOnlyWhileTheTipsAreTogether() {
        var d = Clocked()
        for _ in 0..<3 { d.update(tipDistance: 0.01) }
        d.resume(tipDistance: 0.015)
        XCTAssertTrue(d.isPinched)
        d.resume(tipDistance: 0.05)
        XCTAssertFalse(d.isPinched)
    }

    func testStartResultsCanBeRaisedForWebXR() {
        var d = Clocked(startResults: 4)
        for _ in 0..<3 { XCTAssertFalse(d.update(tipDistance: 0.01)) }
        XCTAssertTrue(d.update(tipDistance: 0.01))
    }

    func testStartResultsCanBeRaisedForWebXRForTheMarginalClose() {
        var d = Clocked(startResults: 4)
        for _ in 0..<3 { XCTAssertFalse(d.update(tipDistance: 0.018)) }
        XCTAssertTrue(d.update(tipDistance: 0.018))
    }

    /// The owner's WebXR guard (2026-11-07): the extra start result is asked of every close, the tips in contact (under
    /// 1.5 cm) included. A shortcut for contact at the native hold (M2b D) is held until a recorded WebXR session can judge it,
    /// since the sim has none of the page's hover-and-select noise.
    func testTipsInContactStillWaitTheWholeStartTimeWithFourResultsAsked() {
        var d = Clocked(startResults: 4)
        XCTAssertFalse(d.update(tipDistance: 0.001))
        XCTAssertFalse(d.update(tipDistance: 0.001))
        XCTAssertFalse(d.update(tipDistance: 0.001), "contact for the native 0.1 s does not start a WebXR pinch")
        XCTAssertTrue(d.update(tipDistance: 0.001))
    }

    func testAMixOfMarginalAndContactResultsCountsTheSame() {
        var d = Clocked(startResults: 4)
        XCTAssertFalse(d.update(tipDistance: 0.018)); XCTAssertFalse(d.update(tipDistance: 0.018))
        XCTAssertFalse(d.update(tipDistance: 0.01))
        XCTAssertTrue(d.update(tipDistance: 0.01), "the close count reaches four")
    }

    // MARK: time, not results (M2 fix 4)

    func testAStartTakesATenthOfASecondAtAnyRate() {
        for hz in [20.0, 30, 60, 120] {
            var d = Clocked(hz: hz)
            var results = 0
            while !d.update(tipDistance: 0.01) { results += 1; XCTAssertLessThan(results, 100) }
            let seconds = Double(results) / hz
            XCTAssertEqual(seconds, 0.1, accuracy: 1.0 / hz + 1e-9, "\(hz) Hz: \(results) results")
        }
    }

    func testAReleaseTakesATenthOfASecondAtAnyRate() {
        for hz in [20.0, 30, 60, 120] {
            var d = Clocked(hz: hz)
            while !d.update(tipDistance: 0.01) {}
            var results = 0
            while d.update(tipDistance: 0.06) { results += 1; XCTAssertLessThan(results, 100) }
            XCTAssertEqual(Double(results) / hz, 0.1, accuracy: 1.0 / hz + 1e-9, "\(hz) Hz")
        }
    }

    func testAStartWaitsAFifthOfASecondThroughUnclearResultsAtAnyRate() {
        for hz in [20.0, 60] {
            var d = Clocked(hz: hz)
            d.update(tipDistance: 0.01)
            for _ in 0..<Int(0.15 * hz) { d.update(tipDistance: 0.03) }
            var kept = false
            for _ in 0..<Int(0.1 * hz) + 2 { kept = d.update(tipDistance: 0.01) || kept }
            XCTAssertTrue(kept, "\(hz) Hz: the count survived 0.15 s of unclear results")
            var e = Clocked(hz: hz)
            e.update(tipDistance: 0.01)
            for _ in 0..<Int(0.3 * hz) { e.update(tipDistance: 0.03) }
            XCTAssertFalse(e.update(tipDistance: 0.01), "\(hz) Hz: 0.3 s cleared it")
        }
    }

    func testAStalledDetectorDoesNotCountAsALongHold() {
        var d = PinchDetector()
        d.update(tipDistance: 0.01, time: 10)
        XCTAssertFalse(d.update(tipDistance: 0.01, time: 14), "a 4 s gap between two results counts as at most 0.075 s")
        XCTAssertTrue(d.update(tipDistance: 0.01, time: 14.05))
    }
}
