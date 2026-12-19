// The own tracker's switch: off by default, saved, launch option wins; the source it picks; the
// health pill's states. Hermetic: each test has its own UserDefaults suite, removed after.
import XCTest
@testable import AfterglowPoseSeam

final class OwnTrackerSettingTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() {
        suite = "afterglow.seam.test.\(name.hashValue)"
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    func testOffByDefaultAndTheSourceStaysARKit() {
        XCTAssertFalse(OwnTrackerSetting.read(launchOptions: [:], defaults: defaults))
        let on = OwnTrackerSetting.read(launchOptions: [:], defaults: defaults)
        XCTAssertEqual(PoseSourceKind.resolve(requested: nil, degreesOfFreedom: 6, ownTracker: on), .arkit)
        XCTAssertEqual(PoseSourceKind.resolve(requested: nil, degreesOfFreedom: 3, ownTracker: on), .ultraWide3DoF)
    }

    func testTheSwitchIsSavedAndReadBackUnderTheAppsKey() {
        OwnTrackerSetting.write(true, defaults: defaults)
        XCTAssertEqual(defaults.object(forKey: "setting.ownTracker") as? Int, 1, "the app's other settings use setting.<name> and 1/0")
        XCTAssertTrue(OwnTrackerSetting.read(launchOptions: [:], defaults: defaults))
        // A fresh read (a new launch) picks the own tracker whatever the DoF setting says.
        for dof in [3, 6] {
            XCTAssertEqual(PoseSourceKind.resolve(requested: nil, degreesOfFreedom: dof,
                                                  ownTracker: OwnTrackerSetting.read(launchOptions: [:], defaults: defaults)), .vio)
        }
        OwnTrackerSetting.write(false, defaults: defaults)
        XCTAssertEqual(defaults.object(forKey: OwnTrackerSetting.key) as? Int, 0)
        XCTAssertFalse(OwnTrackerSetting.read(launchOptions: [:], defaults: defaults))
        XCTAssertEqual(PoseSourceKind.resolve(requested: nil, degreesOfFreedom: 6,
                                              ownTracker: OwnTrackerSetting.read(launchOptions: [:], defaults: defaults)), .arkit)
    }

    func testALaunchOptionWinsOverTheSavedValueAndJunkIsIgnored() {
        OwnTrackerSetting.write(true, defaults: defaults)
        XCTAssertFalse(OwnTrackerSetting.read(launchOptions: ["ownTracker": "0"], defaults: defaults))
        XCTAssertTrue(OwnTrackerSetting.read(launchOptions: ["ownTracker": "1"], defaults: defaults))
        XCTAssertTrue(OwnTrackerSetting.read(launchOptions: ["ownTracker": "yes"], defaults: defaults), "not a number: the saved value")
        OwnTrackerSetting.write(false, defaults: defaults)
        XCTAssertFalse(OwnTrackerSetting.read(launchOptions: ["ownTracker": "on"], defaults: defaults))
    }

    func testNotPersistedIgnoresTheSavedValue() {
        OwnTrackerSetting.write(true, defaults: defaults)
        XCTAssertFalse(OwnTrackerSetting.read(launchOptions: [:], defaults: defaults, persisted: false))
        XCTAssertTrue(OwnTrackerSetting.read(launchOptions: ["ownTracker": "2"], defaults: defaults, persisted: false))
    }

    func testTheDeveloperOptionStillForcesTheTrackerWithTheSwitchOff() {
        XCTAssertEqual(PoseSourceKind.resolve(requested: 2, degreesOfFreedom: 6,
                                              ownTracker: OwnTrackerSetting.read(launchOptions: [:], defaults: defaults)), .vio)
    }

    func testBadgeFollowsHealthAndOnlyGoodShowsSixDoF() {
        XCTAssertEqual(TrackerBadgeState.from(health: nil), .noCamera)
        XCTAssertEqual(TrackerBadgeState.from(health: .good), .tracking)
        XCTAssertEqual(TrackerBadgeState.from(health: .initialising), .starting)
        XCTAssertEqual(TrackerBadgeState.from(health: .degraded), .limited)
        XCTAssertEqual(TrackerBadgeState.from(health: .lost), .lost)
        for s in TrackerBadgeState.allCases {
            // The pill's DoF agrees with what VioDisplay shows for the same health.
            let health: TrackerHealth? = s == .tracking ? .good : s == .starting ? .initialising : s == .limited ? .degraded : s == .lost ? .lost : nil
            let shown = health.map { VioDisplay.choose(health: $0) == .core6DoF ? 6 : 3 } ?? 3
            XCTAssertEqual(s.degreesOfFreedom, shown, "\(s)")
        }
        XCTAssertEqual(TrackerBadgeState.allCases.map(\.light), [2, 1, 1, 0, 0])
    }

    func testTheLogLineSaysWhatTheTrackerDid() {
        let line = TrackerLogLine.text(images: 150, features: 150 * 120, tracked: 150 * 108, previousFeatures: 150 * 120,
                                       costNs: 150 * 2_500_000, worstCostNs: 7_250_000, workingWidth: 960, workingHeight: 540,
                                       reduction: 2, health: "good")
        XCTAssertEqual(line, "[VIO] tracker: 150 images at 960x540 (1/2), 120.0 features per image, 90.0% of tracks survive to the next image, "
                       + "2.50 ms per image (worst 7.25 ms, front-end and filter), health good")
        XCTAssertEqual(TrackerLogLine.text(images: 0, features: 0, tracked: 0, previousFeatures: 0, costNs: 0, worstCostNs: 0,
                                           workingWidth: 0, workingHeight: 0, reduction: 0, health: "lost"),
                       "[VIO] tracker: no images in the interval; health lost")
        // Nothing to survive from: 0%, never a division by zero.
        XCTAssertTrue(TrackerLogLine.text(images: 1, features: 40, tracked: 0, previousFeatures: 0, costNs: 1_000_000, worstCostNs: 1_000_000,
                                          workingWidth: 640, workingHeight: 480, reduction: 1, health: "starting").contains("0.0% of tracks"))
    }
}
