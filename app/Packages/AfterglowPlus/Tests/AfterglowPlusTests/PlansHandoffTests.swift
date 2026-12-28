import XCTest
@testable import AfterglowPlus

final class PlansHandoffTests: XCTestCase {
    /// In the viewer: on its side, nothing else going on.
    private let worn = PlansHandoff.Moment(gravityAlongPhone: 0.05)

    func testNothingOpensInTheViewer() {
        var h = PlansHandoff()
        h.ask(about: .filesPlayer)
        for t in stride(from: 0.0, to: 600, by: 0.5) { XCTAssertFalse(h.shouldOpen(worn, now: t)) }
        XCTAssertTrue(h.waiting)
        XCTAssertEqual(h.wanted, .filesPlayer)
    }

    func testNothingOpensUnasked() {
        var h = PlansHandoff()
        XCTAssertFalse(h.shouldOpen(.init(phoneView: true), now: 0))
        h.returnedToApp()
        XCTAssertFalse(h.shouldOpen(worn, now: 1))
    }

    func testHoldingThePhoneUprightOpensThemOnce() {
        var h = PlansHandoff()
        h.ask(about: nil)
        let upright = PlansHandoff.Moment(gravityAlongPhone: -0.95)
        XCTAssertFalse(h.shouldOpen(upright, now: 10))
        XCTAssertFalse(h.shouldOpen(upright, now: 10.5))
        XCTAssertTrue(h.shouldOpen(upright, now: 11))
        XCTAssertFalse(h.shouldOpen(upright, now: 12))
    }

    /// A tilt of the head passes through; only a steady second counts.
    func testATiltIsNotUpright() {
        var h = PlansHandoff()
        h.ask(about: nil)
        for i in 0..<20 {
            XCTAssertFalse(h.shouldOpen(.init(gravityAlongPhone: 0.9), now: Double(i)))
            XCTAssertFalse(h.shouldOpen(worn, now: Double(i) + 0.8))
        }
    }

    func testThePhoneViewAndComingBackOpenThem() {
        var h = PlansHandoff()
        h.ask(about: nil)
        XCTAssertTrue(h.shouldOpen(.init(phoneView: true), now: 0))
        h.ask(about: nil)
        XCTAssertFalse(h.shouldOpen(worn, now: 1))
        h.returnedToApp()
        XCTAssertTrue(h.shouldOpen(worn, now: 2))
    }

    /// A session, the lock or a game is never interrupted: the plans wait, then open.
    func testTheyWaitForWhatIsGoingOn() {
        for busy in [PlansHandoff.Moment(immersive: true, phoneView: true), .init(locked: true, phoneView: true), .init(playing: true, phoneView: true)] {
            var h = PlansHandoff()
            h.ask(about: nil)
            XCTAssertFalse(h.shouldOpen(busy, now: 0))
            XCTAssertTrue(h.waiting)
            XCTAssertTrue(h.shouldOpen(.init(phoneView: true), now: 1))
        }
    }

    /// Back to the app, but to its lock, with the phone in the viewer again when it opens: nothing pops up in there.
    func testComingBackToALockDoesNotCountLater() {
        var h = PlansHandoff()
        h.ask(about: nil)
        h.returnedToApp()
        XCTAssertFalse(h.shouldOpen(.init(locked: true, gravityAlongPhone: 0.05), now: 0))
        XCTAssertFalse(h.shouldOpen(worn, now: 1))
        XCTAssertTrue(h.waiting)
    }

    func testCancel() {
        var h = PlansHandoff()
        h.ask(about: .allPlaces)
        h.cancel()
        XCTAssertFalse(h.waiting)
        XCTAssertNil(h.wanted)
        XCTAssertFalse(h.shouldOpen(.init(phoneView: true), now: 0))
    }
}
