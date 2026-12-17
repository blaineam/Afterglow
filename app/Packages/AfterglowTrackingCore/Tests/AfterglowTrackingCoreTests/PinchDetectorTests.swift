import XCTest
@testable import AfterglowTrackingCore

/// The pinch detector's rules as they are (2026-12-16): 2 cm to close for three results, 4.5 cm to
/// open for three, a start's count waiting through a few unclear results, guessed tips holding.
final class PinchDetectorTests: XCTestCase {
    func testStartsOnlyAfterThreeResultsUnderTwoCentimetres() {
        var d = PinchDetector()
        XCTAssertFalse(d.update(tipDistance: 0.01))
        XCTAssertFalse(d.update(tipDistance: 0.01))
        XCTAssertTrue(d.update(tipDistance: 0.01))
    }

    func testBetweenTheDistancesDoesNotStartOrRelease() {
        var d = PinchDetector()
        for _ in 0..<10 { XCTAssertFalse(d.update(tipDistance: 0.03)) }
        for _ in 0..<3 { d.update(tipDistance: 0.01) }
        XCTAssertTrue(d.isPinched)
        for _ in 0..<10 { XCTAssertTrue(d.update(tipDistance: 0.03)) }
    }

    func testReleaseNeedsThreeResultsPastFourPointFiveCentimetres() {
        var d = PinchDetector()
        for _ in 0..<3 { d.update(tipDistance: 0.01) }
        XCTAssertTrue(d.update(tipDistance: 0.06))
        XCTAssertTrue(d.update(tipDistance: 0.06))
        XCTAssertFalse(d.update(tipDistance: 0.06))
    }

    func testOneCloseResultResetsTheReleaseCount() {
        var d = PinchDetector()
        for _ in 0..<3 { d.update(tipDistance: 0.01) }
        d.update(tipDistance: 0.06); d.update(tipDistance: 0.06)
        d.update(tipDistance: 0.03)
        XCTAssertTrue(d.update(tipDistance: 0.06))
        XCTAssertTrue(d.update(tipDistance: 0.06))
        XCTAssertFalse(d.update(tipDistance: 0.06))
    }

    func testAStartWaitsThroughFourUnclearResultsButNotFive() {
        var d = PinchDetector()
        d.update(tipDistance: 0.01); d.update(tipDistance: 0.01)
        for _ in 0..<4 { d.update(tipDistance: 0.03) }
        XCTAssertTrue(d.update(tipDistance: 0.01), "the count of 2 survived four results between the distances")
        var e = PinchDetector()
        e.update(tipDistance: 0.01); e.update(tipDistance: 0.01)
        for _ in 0..<5 { e.update(tipDistance: 0.03) }
        XCTAssertFalse(e.update(tipDistance: 0.01), "five results cleared it")
    }

    func testAnUnsureTipHoldsAHeldPinch() {
        var d = PinchDetector()
        for _ in 0..<3 { d.update(tipDistance: 0.01) }
        for _ in 0..<10 { XCTAssertTrue(d.update(tipDistance: 0.2, tipsSure: false)) }
    }

    func testStartIsBlockedWhenNotAllowedAndCountsClear() {
        var d = PinchDetector()
        d.update(tipDistance: 0.01); d.update(tipDistance: 0.01)
        XCTAssertFalse(d.update(tipDistance: 0.01, allowStart: false))
        XCTAssertFalse(d.update(tipDistance: 0.01), "the count started again from zero")
    }

    func testResumeKeepsAPinchOnlyWhileTheTipsAreTogether() {
        var d = PinchDetector()
        for _ in 0..<3 { d.update(tipDistance: 0.01) }
        d.resume(tipDistance: 0.015)
        XCTAssertTrue(d.isPinched)
        d.resume(tipDistance: 0.05)
        XCTAssertFalse(d.isPinched)
    }

    func testStartResultsCanBeRaisedForWebXR() {
        var d = PinchDetector(startResults: 4)
        for _ in 0..<3 { XCTAssertFalse(d.update(tipDistance: 0.01)) }
        XCTAssertTrue(d.update(tipDistance: 0.01))
    }
}
