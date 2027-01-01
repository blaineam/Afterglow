import XCTest
@testable import HandSim

/// What the scorer reproduces today of the failures in KNOWN_ISSUES.md and the plan, pinned so the
/// scorer cannot quietly stop seeing them (a scorer that cannot reproduce a failure is not a
/// trustworthy measure of its fix), and so a fix shows as a deliberate change here. When M2
/// fixes one of these, change its pin in the same commit and say so.
///
/// Not reproduced (the scorer is blind to these until it can): a pinch lost across leaving the picture
/// (edge_exit_return holds it, and the detector model cannot lose a half-out hand), the crossing swap
/// with depth, the web bridge dropping a second hand on the same side (JavaScript, outside the solver),
/// and bursty real chirality errors. The 2 s overlap-hold latch only appears when the hand is blind.
final class FailureModePinTests: XCTestCase {
    static let rows: [String: Metrics] = Dictionary(uniqueKeysWithValues: HandScorer.defaultRows.map { ($0.key, $0.metrics) })
    func row(_ key: String) -> Metrics { Self.rows[key] ?? [:] }

    /// Regression guard (was a pin on the failure: released 1.7 s late, 1.2 s stuck). M2 fix 3: a hand held beside
    /// the other keeps its place but not its pinch.
    func testAPinchEndedWhileHiddenBesideTheOtherHandIsReleasedWithinHalfASecond() {
        for depth in ["none", "lidar"] {
            let m = row("pinch_hidden_behind_hand|\(depth)|native")
            XCTAssertLessThan(m["releaseLatencyMeanMs"] ?? .infinity, 500, depth)
            XCTAssertLessThan(m["stuckPinchSeconds"] ?? .infinity, 0.1, depth)
        }
    }

    /// Regression guard (was a pin on the failure: 12 false pinches a minute, 2.9 s stuck, with and without depth). M2 fix 4: the
    /// tips' distance is over the knuckles' width, which turns with the palm, and a palm turned past 60% of its width starts nothing.
    func testAnEdgeOnPalmGivesNoFalsePinchesWithOrWithoutDepth() {
        for depth in ["none", "lidar"] {
            let m = row("edge_on_false_pinch|\(depth)|native")
            XCTAssertEqual(m["falsePinchesPerMin"] ?? -1, 0, depth)
            XCTAssertLessThan(m["stuckPinchSeconds"] ?? .infinity, 0.1, depth)
        }
    }

    /// The owner's guard against pages acting on every select (2026-11-07): WebXR asks one more result of every close, and it
    /// costs 50 ms of onset latency. M2b D (contact starts at the native hold, cost about 15-30 ms in this sim) is held until a
    /// recorded WebXR session can judge it, so this pins the whole cost again.
    func testWebXRsFourResultsCostFiftyMillisecondsOfOnsetLatency() {
        let native = row("pinch_hold_drag|none|native")["onsetLatencyMeanMs"] ?? 0
        let webxr = row("pinch_hold_drag|none|webxr")["onsetLatencyMeanMs"] ?? 0
        XCTAssertEqual(webxr - native, 50, accuracy: 20)
    }

    /// A tripwire, not evidence the guard holds: the sim has no page-select hover noise and in these rows WebXR gives no more
    /// false pinches than native today (the same in nine of the ten; slow_hesitant_pinch without depth is 4.4 a minute against
    /// 5.0), so this only fails if a later change makes WebXR start more of them than native in these scenarios.
    func testWebXRFalsePinchesStayAtNativeInTheSimsScenarios() {
        for name in ["wave_no_pinch", "edge_on_false_pinch", "edge_on_pitch", "slow_hesitant_pinch", "c_shape_false_pinch"] {
            for depth in ["none", "lidar"] {
                let native = row("\(name)|\(depth)|native")["falsePinchesPerMin"] ?? -1
                let webxr = row("\(name)|\(depth)|webxr")["falsePinchesPerMin"] ?? .infinity
                XCTAssertLessThanOrEqual(webxr, native + 0.01, "\(name) \(depth)")
            }
        }
    }

    /// Regression guard (was a pin on the failure: 4-7 swaps a clasp). M2 fix 2: the slots are paired by least total
    /// distance on the predicted wrist, so the second hand cannot take the first one's slot. Some swaps remain (a hand
    /// merged into the other's observation, then found again), so the bound is not zero.
    func testOverlappingHandsSwapSlotsFarLessThanTheOneAtATimePairingDid() {
        XCTAssertLessThan(row("clasp_overlap|none|native")["slotSwaps"] ?? .infinity, 3)
        XCTAssertLessThan(row("clasp_overlap|lidar|native")["slotSwaps"] ?? .infinity, 3)
        XCTAssertLessThan(row("pinch_hidden_behind_hand|lidar|native")["slotSwaps"] ?? .infinity, 1)
    }

    func testWithoutDepthTheHandIsPlacedFarWorseThanWithIt() {
        let none = row("pinch_hold_drag|none|native")["jointErrP50Mm"] ?? 0
        let lidar = row("pinch_hold_drag|lidar|native")["jointErrP50Mm"] ?? 0
        XCTAssertGreaterThan(none, 2 * lidar, "the learned palm size alone puts it centimetres off a subject whose palm is not 5.5 cm")
    }

    /// Still a pin, M2 fix 4 did not win it: the C-shape's tips are 2.5 cm apart in space and sit at the close distance in the
    /// image whatever the scaling, and only a depth cue could tell them from a pinch, which the owner took out in 2026-11-07
    /// (LiDAR at 40 cm cannot see two fingertips apart).
    func testACShapedHandTurnedSoItsTipsCrossGivesFalsePinches() {
        for depth in ["none", "lidar"] {
            XCTAssertGreaterThan(row("c_shape_false_pinch|\(depth)|native")["falsePinchesPerMin"] ?? 0, 6, depth)
        }
    }

    func testTheOpennessGuardHoldsWhenTheFingersPointAtTheCamera() {
        XCTAssertEqual(row("edge_on_pitch|lidar|native")["falsePinchesPerMin"] ?? -1, 0, "the guard works for pitch: a fix for yaw must keep it")
    }

    /// M2b E: the clasp rows carry no lag (their hands swap slots, which the scorer leaves out), so the two-slot lag is guarded here,
    /// by two hands that sweep side by side and never swap. The figure being present is what lets the baseline check see it.
    func testTwoHandsSweepingSideBySideMeasureLagForTwoSlotsWithoutSwaps() {
        for depth in ["none", "lidar"] {
            let m = row("two_hands_sweep|\(depth)|native")
            XCTAssertEqual(m["slotSwaps"] ?? -1, 0, depth)
            // Was 100 to 200 while every result moved the hands at once: the steps of a jump line up late (see CHANGELOG, `trailMs`).
            XCTAssertGreaterThan(m["lagMs"] ?? 0, 40, "a lag figure exists, \(depth)")
            XCTAssertLessThan(m["lagMs"] ?? .infinity, 100, depth)
            XCTAssertGreaterThan(m["trailMs"] ?? 0, 50, "a trail figure exists, \(depth)")
            XCTAssertLessThan(m["trailMs"] ?? .infinity, 110, depth)
        }
    }

    func testTheKnownBlindSpotsStayDocumented() {
        XCTAssertGreaterThan(row("edge_exit_return|none|native")["pinchF1"] ?? 0, 0.8, "not reproduced: a pinch carried out of view and back survives")
        XCTAssertEqual(row("two_hand_cross|lidar|native")["slotSwaps"] ?? -1, 0, "not reproduced with depth: the crossing swap")
    }
}
