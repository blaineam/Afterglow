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
        XCTAssertFalse(s.vioTrace)
        XCTAssertFalse(s.vioTracePixels)
        XCTAssertFalse(s.ownTracker, "the own tracker's switch is off by default")
        XCTAssertEqual(PoseSourceKind.resolve(requested: s.poseSourceOption, degreesOfFreedom: s.degreesOfFreedom, ownTracker: s.ownTracker), .arkit)
    }

    /// The switch picks the own tracker, and the Settings window's row flips it.
    func testTheSwitchSelectsTheOwnTracker() throws {
        let s = Settings(launchOptions: [:], persist: false)
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let window = SettingsWindow(device: device, settings: s)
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
        XCTAssertTrue(vio.vioTrace)
        XCTAssertFalse(vio.vioTracePixels, "no pixels unless separately asked for")
        let pixels = Settings(launchOptions: ["vioTrace": "1", "vioTracePixels": "1"], persist: false)
        XCTAssertTrue(pixels.vioTracePixels)
        let pixelsAlone = Settings(launchOptions: ["vioTracePixels": "1"], persist: false)
        XCTAssertFalse(pixelsAlone.vioTracePixels, "pixels only go with a trace")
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
