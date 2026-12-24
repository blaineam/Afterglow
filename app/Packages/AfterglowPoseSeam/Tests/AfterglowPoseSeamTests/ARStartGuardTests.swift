// The ladder down from an ARKit that aborts while starting. Each `launch` is a new process.
import XCTest
@testable import AfterglowPoseSeam

final class ARStartGuardTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() {
        suite = "afterglow.arstart.test.\(name.hashValue)"
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    private func launch(_ system: String = "27.3 (24C5058a)") -> ARStartGuard {
        ARStartGuard(defaults: defaults, system: system)
    }

    /// A launch whose start never finishes.
    private func crash() { launch().starting() }

    func testHealthyLaunchesStayFull() {
        for _ in 0..<5 {
            let guardian = launch()
            XCTAssertEqual(guardian.level, .full)
            guardian.starting()
            guardian.survived()
        }
    }

    func testOneUnfinishedStartChangesNothing() {
        crash()
        XCTAssertEqual(launch().level, .full)
    }

    func testTwoInARowDropPlanesAndTwoMoreDropARKit() {
        crash(); crash()
        XCTAssertEqual(launch().level, .noPlanes)
        crash(); crash()
        XCTAssertEqual(launch().level, .noARKit)
        XCTAssertEqual(launch().level, .noARKit)
    }

    func testAStartThatSurvivesClearsTheStrike() {
        crash()
        let guardian = launch()
        guardian.starting()
        guardian.survived()
        crash()
        XCTAssertEqual(launch().level, .full)
    }

    func testAnAbandonedStartIsNotAStrike() {
        for _ in 0..<4 {
            let guardian = launch()
            guardian.starting()
            guardian.abandoned()
        }
        XCTAssertEqual(launch().level, .full)
    }

    func testSurvivingWithoutPlanesKeepsThemOff() {
        crash(); crash()
        let guardian = launch()
        guardian.starting()
        guardian.survived()
        XCTAssertEqual(launch().level, .noPlanes)
    }

    func testAnOSUpdateTriesEverythingAgain() {
        crash(); crash(); crash(); crash()
        XCTAssertEqual(launch().level, .noARKit)
        XCTAssertEqual(launch("27.3 (24C60)").level, .full)
    }
}
