import XCTest
import AfterglowTrackingCore

/// The App Store abort in ARKit's semantic segmentation set-up: in 9 of 13 logs Vision was loading
/// the hand-pose model on the Neural Engine at the same moment. The first camera image handed to the
/// hand tracker is what starts that load, so none goes until ARKit is past its start.
final class HandStartGateTests: XCTestCase {
    func testHoldsImagesWhileARKitIsStillStarting() {
        var gate = HandStartGate()
        XCTAssertFalse(gate.admits(trackingNormal: false, timestamp: 100))
        XCTAssertFalse(gate.admits(trackingNormal: false, timestamp: 103.8))
    }

    func testOpensAtNormalTrackingAndStaysOpen() {
        var gate = HandStartGate()
        XCTAssertFalse(gate.admits(trackingNormal: false, timestamp: 100))
        XCTAssertTrue(gate.admits(trackingNormal: true, timestamp: 101))
        XCTAssertTrue(gate.admits(trackingNormal: false, timestamp: 101.1), "tracking lost later does not stop the hands")
    }

    /// A dark room may never reach normal tracking; the hands still start.
    func testOpensAfterTheLongestWaitWithoutNormalTracking() {
        var gate = HandStartGate()
        XCTAssertFalse(gate.admits(trackingNormal: false, timestamp: 100))
        XCTAssertFalse(gate.admits(trackingNormal: false, timestamp: 104.9))
        XCTAssertTrue(gate.admits(trackingNormal: false, timestamp: 105))
        XCTAssertTrue(gate.admits(trackingNormal: false, timestamp: 105.1))
    }
}
