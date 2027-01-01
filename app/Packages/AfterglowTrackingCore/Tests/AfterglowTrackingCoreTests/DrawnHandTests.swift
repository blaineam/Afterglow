import XCTest
import simd
@testable import AfterglowTrackingCore

/// What the wearer sees between and across the detector's results: the hand drawn at 60 frames a second from 20 results.
final class DrawnHandTests: XCTestCase {
    private typealias R = Rig

    /// A hand swept across the picture and back (30 cm each way at 45 cm, up to about 0.9 m/s), its results reaching the solver 80 ms after
    /// their images, drawn 60 times a second for a display 20 ms ahead. Returns the wrist's x as drawn and as it truly was, per frame.
    private func sweep(eased: Bool, wobble: Float = 0) -> [(drawn: Float, truth: Float)] {
        func x(_ t: Double) -> Float { 960 + 450 * sinf(Float(t) * 6) }
        let solver = HandSolver()
        var out: [(Float, Float)] = []
        for k in 0..<240 {
            let now = 100 + Double(k) / 60
            if k % 3 == 2, k >= 8 {
                let image = now - 0.08
                let noise: Float = (k / 3) % 2 == 0 ? wobble : -wobble
                solver.ingest([R.hand(at: SIMD2(x(image) + noise, 720))], frame: R.frame(image), detectorMs: 5, shownAt: eased ? now + 0.0033 : nil)
            }
            let display = now + 0.02
            if k > 60, let hand = solver.hands(at: display).first { out.append((hand.joints[HandGeometry.wrist].x, (x(display) - 960) / 1384 * hand.distance)) }
        }
        return out
    }

    /// The root mean square change of step from frame to frame, metres: what shaking is.
    private func shake(_ path: [Float]) -> Float {
        let d = zip(path.dropFirst(2), zip(path.dropFirst(), path)).map { $0 - 2 * $1.0 + $1.1 }
        return (d.reduce(0) { $0 + $1 * $1 } / Float(d.count)).squareRoot()
    }

    func testAMovingHandIsNotDrawnInTwentyJumpsASecond() {
        let stepped = sweep(eased: false), eased = sweep(eased: true)
        let real = shake(eased.map(\.truth))
        let before = shake(stepped.map(\.drawn)), after = shake(eased.map(\.drawn))
        XCTAssertLessThan(after, before * 0.65, "\(before * 1000) to \(after * 1000) mm a frame, the hand's own \(real * 1000)")
    }

    /// Taking a correction up over a few frames leaves a fast hand a little further off than taking it at once would (about a seventh here,
    /// 50 mm against 44 at up to 0.9 m/s): the price of the evenness, held to this.
    func testEasingCostsLittleOfAFastHandsPlace() {
        func behind(_ p: [(drawn: Float, truth: Float)]) -> Float { (p.reduce(0) { $0 + ($1.drawn - $1.truth) * ($1.drawn - $1.truth) } / Float(p.count)).squareRoot() }
        XCTAssertLessThan(behind(sweep(eased: true)), behind(sweep(eased: false)) * 1.2)
    }

    /// At the time it was last drawn for, the hand stays exactly where it was when the next result comes.
    func testAResultDoesNotMoveTheHandThatIsOnTheScreen() throws {
        let solver = HandSolver()
        for i in 0..<10 { solver.ingest([R.hand(at: SIMD2(600 + 25 * Float(i), 720))], frame: R.frame(1 + Double(i) * 0.05), detectorMs: 5, shownAt: 1.08 + Double(i) * 0.05) }
        let before = try XCTUnwrap(solver.hands(at: 1.55).first)
        solver.ingest([R.hand(at: SIMD2(820, 700), tipGapPx: 120)], frame: R.frame(1.5), detectorMs: 5, shownAt: 1.55)
        let after = try XCTUnwrap(solver.hands(at: 1.55).first)
        for (a, b) in zip(before.joints, after.joints) { XCTAssertEqual(simd_distance(a, b), 0, accuracy: 1e-5) }
        // And a tenth of a second on it is where the result says.
        let eased = try XCTUnwrap(solver.hands(at: 1.65).first)
        let plain = HandSolver()
        for i in 0..<10 { plain.ingest([R.hand(at: SIMD2(600 + 25 * Float(i), 720))], frame: R.frame(1 + Double(i) * 0.05), detectorMs: 5) }
        plain.ingest([R.hand(at: SIMD2(820, 700), tipGapPx: 120)], frame: R.frame(1.5), detectorMs: 5)
        let direct = try XCTUnwrap(plain.hands(at: 1.65).first)
        for (a, b) in zip(eased.joints, direct.joints) { XCTAssertEqual(simd_distance(a, b), 0, accuracy: 0.001) }
    }

    /// The pinch is judged on what the detector saw, never on the eased drawing.
    func testEasingChangesNoPinch() {
        let eased = HandSolver(), plain = HandSolver()
        for i in 0..<80 {
            let t = 1 + Double(i) * 0.05
            let hand = R.hand(at: SIMD2(700 + 6 * Float(i), 720), tipGapPx: (20..<50).contains(i) ? 12 : 200)
            eased.ingest([hand], frame: R.frame(t), detectorMs: 5, shownAt: t + 0.09)
            plain.ingest([hand], frame: R.frame(t), detectorMs: 5)
            XCTAssertEqual(eased.hands(at: t + 0.09).first?.pinched, plain.hands(at: t + 0.09).first?.pinched, "result \(i)")
        }
    }

    /// A hand that comes into view, or comes back after it was lost, is drawn where it is, not sliding in from where another was.
    func testAHandThatAppearsIsDrawnWhereItIsAtOnce() throws {
        let solver = HandSolver()
        for i in 0..<10 { solver.ingest([R.hand(at: SIMD2(500, 720))], frame: R.frame(1 + Double(i) * 0.05), detectorMs: 5, shownAt: 1.08 + Double(i) * 0.05) }
        solver.ingest([], frame: R.frame(3), detectorMs: 5, shownAt: 3.08)
        XCTAssertTrue(solver.hands(at: 3.08).isEmpty)
        solver.ingest([R.hand(at: SIMD2(1400, 720))], frame: R.frame(3.05), detectorMs: 5, shownAt: 3.13)
        let hand = try XCTUnwrap(solver.hands(at: 3.13).first)
        XCTAssertEqual(hand.joints[HandGeometry.indexTip - 3].x, (1400 - 30 * 1.5 * 2 - 960) / 1384 * hand.distance, accuracy: 0.002)
    }

    /// A still hand whose landmarks wobble by a pixel or so each result is held steady, and its fingers steadier than before they had their own filter.
    func testAStillHandIsHeldSteady() {
        let solver = HandSolver()
        var path: [SIMD3<Float>] = []
        for i in 0..<200 {
            let t = 1 + Double(i) * 0.05
            var hand = R.hand()
            for j in hand.landmarks.indices { hand.landmarks[j] += SIMD2(sinf(Float(i * 7 + j * 13)), cosf(Float(i * 11 + j * 5))) * 1.5 }
            solver.ingest([hand], frame: R.frame(t), detectorMs: 5, shownAt: t + 0.08)
            if i > 40, let h = solver.hands(at: t + 0.1).first { path.append(h.joints[HandGeometry.indexTip]) }
        }
        let steps = zip(path, path.dropFirst()).map { simd_distance($0, $1) }
        let rms = (steps.reduce(0) { $0 + $1 * $1 } / Float(steps.count)).squareRoot()
        XCTAssertLessThan(rms, 0.0005, "\(rms * 1000) mm a result")   // the wobble itself is about 0.7 mm
    }

    /// Reading the hands, however often and for whatever time, never changes what a later result makes of them.
    func testReadingChangesNothing() {
        let quiet = HandSolver(), polled = HandSolver()
        for i in 0..<60 {
            let t = 1 + Double(i) * 0.05
            let hand = [R.hand(at: SIMD2(600 + 10 * Float(i), 720))]
            for s in [quiet, polled] { s.ingest(hand, frame: R.frame(t), detectorMs: 5, shownAt: t + 0.09) }
            for k in 0..<7 { _ = polled.hands(at: t + Double(k) * 0.03) }
            XCTAssertTrue(sameHands(quiet.handsWithSlots(at: t + 0.1), polled.handsWithSlots(at: t + 0.1)), "result \(i)")
        }
    }
}
