import Metal
import XCTest
import simd
import AfterglowPoseSeam
@testable import Afterglow

/// The pose-source seam in the app (plan docs/plans/own-6dof-tracker.md, M1): the launch options
/// that select the own tracker and its recorder are launch-only and default off, the DoF setting
/// keeps choosing between ARKit and the ultra-wide as before, and the predictor takes an injected
/// motion source. The rules themselves are tested on the host in app/Packages/AfterglowPoseSeam.
@MainActor
final class PoseSourceSettingsTests: XCTestCase {
    func testDefaultsLeaveARKitInChargeAndRecordNothing() {
        let s = Settings(launchOptions: [:], persist: false)
        XCTAssertNil(s.poseSourceOption)
        XCTAssertFalse(s.recordTrackerSession, "nothing records unless the person switches it on")
        XCTAssertFalse(s.recordTrackerImages)
        XCTAssertFalse(s.showTrackerStatus, "the tracker's status pill is hidden by default")
        XCTAssertFalse(s.ownTracker, "the own tracker's switch is off by default")
        XCTAssertEqual(PoseSourceKind.resolve(requested: s.poseSourceOption, degreesOfFreedom: s.degreesOfFreedom, ownTracker: s.ownTracker), .arkit)
    }

    /// The switch picks the own tracker, and the Settings window's row flips it.
    func testTheSwitchSelectsTheOwnTracker() throws {
        let s = Settings(launchOptions: [:], persist: false)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let window = SettingsWindow(device: device, settings: s)
        window.allows = { _ in true }
        window.press("toggle:tracker")
        XCTAssertTrue(s.ownTracker)
        XCTAssertEqual(PoseSourceKind.resolve(requested: s.poseSourceOption, degreesOfFreedom: s.degreesOfFreedom, ownTracker: s.ownTracker), .vio)
        window.press("toggle:tracker")
        XCTAssertFalse(s.ownTracker)
        XCTAssertEqual(PoseSourceKind.resolve(requested: s.poseSourceOption, degreesOfFreedom: s.degreesOfFreedom, ownTracker: s.ownTracker), .arkit)
        let on = Settings(launchOptions: ["ownTracker": "1"], persist: false)
        XCTAssertTrue(on.ownTracker)
    }

    func testTheDoFSettingStillPicksTheUltraWide() {
        let s = Settings(launchOptions: ["dof": "3"], persist: false)
        XCTAssertEqual(PoseSourceKind.resolve(requested: s.poseSourceOption, degreesOfFreedom: s.degreesOfFreedom), .ultraWide3DoF)
    }

    func testHiddenOptionsSelectTheTrackerAndPixelsNeedTheirOwnOption() {
        let vio = Settings(launchOptions: ["poseSource": "2", "vioTrace": "1"], persist: false)
        XCTAssertEqual(PoseSourceKind.resolve(requested: vio.poseSourceOption, degreesOfFreedom: vio.degreesOfFreedom), .vio)
        #if DEBUG
        XCTAssertTrue(vio.recordTrackerSession, "a developer build may start a recording from the launch option")
        #else
        XCTAssertFalse(vio.recordTrackerSession, "a release build never starts one from a launch option alone")
        #endif
        XCTAssertFalse(vio.recordTrackerImages, "no images unless separately asked for")
        let pixelsAlone = Settings(launchOptions: ["vioTracePixels": "1"], persist: false)
        XCTAssertFalse(pixelsAlone.recordTrackerImages, "images only go with a recording")
        XCTAssertFalse(pixelsAlone.recordTrackerSession)
    }

    /// The recording switches never come back on by themselves, and leave with the own tracker.
    func testRecordingSwitchesGoOffWithTheOwnTracker() {
        let s = Settings(launchOptions: ["ownTracker": "1"], persist: false)
        s.recordTrackerSession = true
        s.recordTrackerImages = true
        s.ownTracker = false
        XCTAssertFalse(s.recordTrackerSession)
        XCTAssertFalse(s.recordTrackerImages)
    }

    /// The tracker page: the status row and the recording rows exist only while the own tracker is on,
    /// recording and images are two separate switches, and images cannot be changed during a recording.
    func testTheTrackerPageHoldsTheOptInSwitches() throws {
        let s = Settings(launchOptions: [:], persist: false)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let window = SettingsWindow(device: device, settings: s)
        window.allows = { _ in true }
        XCTAssertNil(window.panel.buttons.first { $0.id == "nav:tracker" }, "no tracker page while the own tracker is off")
        window.press("nav:tracker")
        XCTAssertEqual(window.page, .main)
        s.ownTracker = true
        window.layout()
        XCTAssertNotNil(window.panel.buttons.first { $0.id == "nav:tracker" })
        window.press("nav:tracker")
        XCTAssertEqual(window.page, .tracker)
        window.press("toggle:status")
        XCTAssertTrue(s.showTrackerStatus)
        window.press("toggle:images")
        XCTAssertFalse(s.recordTrackerImages, "the first press only asks: they can show the room and people")
        window.press("toggle:images")
        XCTAssertTrue(s.recordTrackerImages)
        XCTAssertFalse(s.recordTrackerSession, "images alone record nothing")
        window.press("toggle:record")
        XCTAssertTrue(s.recordTrackerSession)
        window.press("toggle:images")
        XCTAssertTrue(s.recordTrackerImages, "locked while recording")
        window.press("toggle:record")
        XCTAssertFalse(s.recordTrackerSession)
        XCTAssertFalse(s.recordTrackerImages, "each recording asks for images again")
        s.ownTracker = false
        window.layout()
        XCTAssertEqual(window.page, .main, "the page closes with the own tracker")
    }

    /// One recording reached the developer three times: a sent one says so, and a very short one says that longer helps.
    func testTheRecordingsListSaysWhatWasSentAndWhatIsVeryShort() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("list-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TrackerRecordingStore(root: root, availableBytes: { 1 << 40 })
        let made = try store.create(now: Date(), imagesIncluded: false, deviceModel: "iPhone15,2", osVersion: "26.1", appVersion: "1.0")
        var meta = made.meta
        meta.durationSeconds = 2.7
        meta.stoppedBecause = TrackerRecordingRules.StopReason.user.rawValue
        try store.write(meta)
        store.setActive(nil)
        let window = SettingsWindow(device: try XCTUnwrap(MTLCreateSystemDefaultDevice()), settings: Settings(launchOptions: ["ownTracker": "1"], persist: false))
        window.store = store
        window.press("nav:recordings")
        func row(_ id: String) throws -> ScenePanel.Button { try XCTUnwrap(window.panel.buttons.first { $0.id == "\(id):\(meta.id)" }, id) }
        XCTAssertEqual(try row("rec:what").label, String(localized: "Very short. 10 seconds or more helps most."))
        XCTAssertEqual(try row("rec:dev").value, "")
        store.markShared(id: meta.id, now: Date())
        window.refreshRecordings(synchronously: true)
        window.layout()
        XCTAssertEqual(try row("rec:dev").value, String(localized: "Sent"))
    }

    /// A scripted motion source drives the predictor: the attitude it reports and the taps it
    /// reads come from the injected readings, with no CoreMotion.
    func testPredictorRunsOnAnInjectedMotionSource() throws {
        let source = ScriptedMotion()
        let predictor = PosePredictor(motion: source)
        let taps = TapBox()
        predictor.onTap = { taps.add($0) }
        predictor.start()
        for i in 0..<10 {
            source.send(MotionReading(timestamp: Double(i) / 100, attitude: simd_quatd(angle: 0, axis: SIMD3(0, 0, 1)), rotationRate: .zero,
                                      userAcceleration: i == 5 ? SIMD3(0, 0, 2) : .zero))
        }
        XCTAssertNotNil(predictor.attitudeCameraTransform(at: 0.05))
        XCTAssertEqual(taps.values, [1], "one tap from the 2 g spike")
        predictor.stop()
        XCTAssertNil(predictor.attitudeCameraTransform(at: 0.05), "stop forgets the history")
        XCTAssertFalse(source.running)
    }
}

private final class TapBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Int] = []
    func add(_ v: Int) { lock.lock(); stored.append(v); lock.unlock() }
    var values: [Int] { lock.lock(); defer { lock.unlock() }; return stored }
}

private final class ScriptedMotion: MotionSource, @unchecked Sendable {
    private var handler: (@Sendable (MotionReading) -> Void)?
    private(set) var running = false
    var isAvailable: Bool { true }
    var isRunning: Bool { running }
    func start(_ handler: @escaping @Sendable (MotionReading) -> Void) { self.handler = handler; running = true }
    func stop() { handler = nil; running = false }
    func send(_ r: MotionReading) { handler?(r) }
}
