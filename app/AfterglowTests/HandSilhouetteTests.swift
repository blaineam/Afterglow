import XCTest
import simd
import AfterglowTrackingCore
@testable import Afterglow

/// The hand drawn as a filled silhouette: both passes (outline, then fill) emit whole triangles,
/// nothing is degenerate-NaN, and a pinch gets its dot.
final class HandSilhouetteTests: XCTestCase {
    func hand(pinched: Bool) -> TrackedHandState {
        var joints = [SIMD3<Float>](repeating: .zero, count: 21)
        joints[0] = SIMD3(0, 0, 0.4)
        for finger in 0..<5 {
            let base = 1 + finger * 4
            for k in 0..<4 { joints[base + k] = SIMD3(Float(finger - 2) * 0.02, -0.04 - 0.025 * Float(k), 0.4) }
        }
        return TrackedHandState(joints: joints, pinched: pinched, pinchPoint: joints[8], handedness: 1, confidence: 1, distance: 0.4)
    }

    func testSilhouetteIsWholeFiniteTriangles() {
        var overlay = HandOverlay()
        overlay.addHand(hand(pinched: false), eye: .zero)
        XCTAssertGreaterThan(overlay.vertices.count, 300)
        XCTAssertEqual(overlay.vertices.count % 3, 0)
        XCTAssertTrue(overlay.vertices.allSatisfy { $0.position.x.isFinite && $0.position.y.isFinite && $0.position.z.isFinite })
        // Far fewer vertices than the 1 MB overlay buffer holds, for two hands.
        XCTAssertLessThan(overlay.vertices.count * 2 * MemoryLayout<OverlayVertex>.stride, 1 << 19)
    }

    func testPinchAddsADot() {
        var open = HandOverlay(), pinched = HandOverlay()
        open.addHand(hand(pinched: false), eye: .zero)
        pinched.addHand(hand(pinched: true), eye: .zero)
        XCTAssertEqual(pinched.vertices.count, open.vertices.count + 6)
    }
}
