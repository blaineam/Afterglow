import XCTest
import Foundation

/// The package must stay free of Apple frameworks that tie it to a device: no Vision, ARKit,
/// AVFoundation, UIKit, CoreVideo, CoreImage, Metal or wall-clock reads, so it runs under plain
/// `swift test` and can be replayed from a trace (plan: docs/plans/hand-tracking.md, M0).
final class PortabilityTests: XCTestCase {
    func testSourcesImportOnlyFoundationAndSimd() throws {
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/AfterglowTrackingCore")
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThanOrEqual(files.count, 5)
        let allowed: Set<String> = ["Foundation", "simd"]
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for line in text.split(separator: "\n") where line.hasPrefix("import ") || line.hasPrefix("@preconcurrency import ") {
                let module = line.split(separator: " ").last.map(String.init) ?? ""
                XCTAssertTrue(allowed.contains(module), "\(file.lastPathComponent) imports \(module)")
            }
            for clock in ["CACurrentMediaTime", "Date()", "ProcessInfo.processInfo.systemUptime", "DispatchTime.now"] {
                XCTAssertFalse(text.contains(clock), "\(file.lastPathComponent) reads a clock (\(clock)): time is the frame's timestamp")
            }
        }
    }
}
