import XCTest
@testable import AfterglowTrackingCore

final class ImageCadenceTests: XCTestCase {
    /// Images taken a second over ten seconds, and the longest wait between two, in camera images.
    private func run(camera interval: Double, hertz: Int, jitter: Double = 0) -> (rate: Double, longest: Int) {
        var cadence = ImageCadence(hertz: hertz)
        let count = Int(10 / interval)
        var taken: [Int] = []
        for k in 0..<count where cadence.takes(imageAt: 6598.15 + Double(k) * interval + (k % 2 == 0 ? jitter : -jitter)) { taken.append(k) }
        return (Double(taken.count) / 10, zip(taken, taken.dropFirst()).map { $1 - $0 }.max() ?? 0)
    }

    /// The rule before this one, for what it did.
    private func oldRate(camera interval: Double, hertz: Int) -> Double {
        var next = 0.0, taken = 0
        for k in 0..<Int(10 / interval) {
            let t = 6598.15 + Double(k) * interval
            if t >= next { taken += 1; next = t + 1 / Double(hertz) }
        }
        return Double(taken) / 10
    }

    /// A camera a hair quicker than 60 a second lost a quarter of the results; one a hair slower did not.
    func testTwentyASecondFromACameraEitherSideOfSixty() {
        XCTAssertEqual(oldRate(camera: 0.016673, hertz: 20), 20, accuracy: 0.2)
        XCTAssertEqual(oldRate(camera: 0.016655, hertz: 20), 15, accuracy: 0.2)
        for interval in [0.016655, 1.0 / 60, 0.016673] {
            let r = run(camera: interval, hertz: 20)
            XCTAssertEqual(r.rate, 20, accuracy: 0.2, "\(interval)")
            XCTAssertLessThanOrEqual(r.longest, 4, "\(interval)")
        }
    }

    func testImagesThatComeALittleUnevenlyKeepTheRate() {
        for interval in [0.016655, 0.016673] { XCTAssertEqual(run(camera: interval, hertz: 20, jitter: 0.0004).rate, 20, accuracy: 0.2) }
    }

    /// The Settings row goes in fives: 25 gave 20, and a warm phone's camera at 30 gave 15 for 20.
    func testARateTheCameraDoesNotDivideIntoIsMetOnAverage() {
        XCTAssertEqual(run(camera: 1.0 / 60, hertz: 25).rate, 25, accuracy: 0.3)
        XCTAssertEqual(run(camera: 1.0 / 30, hertz: 20).rate, 20, accuracy: 0.3)
        XCTAssertEqual(run(camera: 1.0 / 60, hertz: 45).rate, 45, accuracy: 0.5)
    }

    func testNeverMoreThanTheCameraOrTheWantedRate() {
        XCTAssertEqual(run(camera: 1.0 / 30, hertz: 60).rate, 30, accuracy: 0.2)
        for hertz in [5, 10, 15, 20, 30, 60] { XCTAssertLessThanOrEqual(run(camera: 1.0 / 60, hertz: hertz).rate, Double(hertz) + 0.3) }
    }

    /// A detector busy for a while does not get a burst of images to catch up, and one image at a time goes to it.
    func testABusyDetectorIsNotCaughtUpInABurst() {
        var cadence = ImageCadence(hertz: 20)
        var taken: [Int] = []
        for k in 0..<120 where cadence.takes(imageAt: 100 + Double(k) / 60, free: !(10..<40).contains(k)) { taken.append(k) }
        XCTAssertFalse(taken.contains { (10..<40).contains($0) })
        let after = taken.filter { $0 >= 40 }
        XCTAssertEqual(after.first, 40)
        XCTAssertTrue(zip(after, after.dropFirst()).allSatisfy { $1 - $0 >= 2 }, "\(after)")
    }

    /// A new camera's clock can start behind the old one's, and images stop while the app is away.
    func testAClockThatGoesBackOrAPauseStartsOver() {
        var cadence = ImageCadence(hertz: 20)
        XCTAssertTrue(cadence.takes(imageAt: 500))
        XCTAssertFalse(cadence.takes(imageAt: 500.0167))
        XCTAssertTrue(cadence.takes(imageAt: 3))
        XCTAssertFalse(cadence.takes(imageAt: 3.0167))
        XCTAssertTrue(cadence.takes(imageAt: 90))
    }

    func testAChangedRateIsFollowed() {
        var cadence = ImageCadence(hertz: 20)
        func count(_ range: Range<Int>) -> Int { range.filter { cadence.takes(imageAt: 10 + Double($0) / 60) }.count }
        XCTAssertEqual(Double(count(0..<600)) / 10, 20, accuracy: 0.3)
        cadence.hertz = 60
        XCTAssertEqual(Double(count(600..<1200)) / 10, 60, accuracy: 0.5)
    }
}
