import XCTest
@testable import AfterglowPlus

final class ExperienceAllowanceTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private func held(_ id: String) -> ExperienceAllowance.Held { .init(id: id, title: id.uppercased()) }
    private func full() -> ExperienceAllowance {
        var a = ExperienceAllowance()
        for id in ["a", "b", "c"] { XCTAssertTrue(a.use(held(id), at: start)) }
        return a
    }

    func testThreeDifferentAWeekThenFull() {
        var a = full()
        XCTAssertEqual(a.decide("d", at: start), .full)
        XCTAssertFalse(a.use(held("d"), at: start))
        XCTAssertEqual(a.held(at: start).map(\.id), ["a", "b", "c"])
    }

    func testGoingBackCostsNothing() {
        var a = ExperienceAllowance()
        for _ in 0..<10 { XCTAssertTrue(a.use(held("a"), at: start)) }
        XCTAssertEqual(a.held(at: start).count, 1)
        XCTAssertEqual(a.decide("a", at: start), .again)
        XCTAssertEqual(a.decide("b", at: start), .new)
        XCTAssertEqual(full().decide("b", at: start), .again)
    }

    func testSwappingMakesRoom() {
        var a = full()
        XCTAssertTrue(a.swap(out: "b", for: held("d"), at: start))
        XCTAssertEqual(a.held(at: start).map(\.id), ["a", "c", "d"])
        XCTAssertEqual(a.decide("b", at: start), .full)
        // One that isn't held can't be swapped out to get a fourth.
        XCTAssertFalse(a.swap(out: "zzz", for: held("e"), at: start))
        XCTAssertEqual(a.held(at: start).count, 3)
    }

    func testTheWeekEndsSevenDaysAfterTheFirst() {
        var a = full()
        let almost = start.addingTimeInterval(7 * 86_400 - 1), over = start.addingTimeInterval(7 * 86_400)
        XCTAssertEqual(a.renews(at: almost), over)
        XCTAssertEqual(a.decide("d", at: almost), .full)
        XCTAssertEqual(a.held(at: over), [])
        XCTAssertNil(a.renews(at: over))
        XCTAssertTrue(a.use(held("d"), at: over))
        XCTAssertEqual(a.held(at: over).map(\.id), ["d"])
        XCTAssertEqual(a.renews(at: over), over.addingTimeInterval(7 * 86_400))
        // A swap asked for just as the week ran out simply starts the new week.
        var b = full()
        XCTAssertTrue(b.swap(out: "a", for: held("d"), at: over))
        XCTAssertEqual(b.held(at: over).map(\.id), ["d"])
    }

    /// A clock set back does not empty the week early or leave it stuck.
    func testAClockSetBack() {
        let a = full()
        XCTAssertEqual(a.held(at: start.addingTimeInterval(-86_400)).count, 3)
    }

    func testItSurvivesALaunch() {
        let defaults = UserDefaults(suiteName: "plus-allowance-tests")!
        defaults.removePersistentDomain(forName: "plus-allowance-tests")
        XCTAssertEqual(ExperienceAllowance.load(from: defaults), ExperienceAllowance())
        let a = full()
        a.save(to: defaults)
        XCTAssertEqual(ExperienceAllowance.load(from: defaults), a)
    }
}
