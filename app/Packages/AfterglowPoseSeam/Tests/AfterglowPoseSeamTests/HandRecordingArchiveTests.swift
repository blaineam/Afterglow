// SPDX-License-Identifier: AGPL-3.0-or-later
import XCTest
@testable import AfterglowPoseSeam

final class HandRecordingArchiveTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("handarchive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func part(_ n: Int, _ text: String) throws -> URL {
        let url = root.appendingPathComponent(String(format: "handtrace-20270115-081500-iPhone15-2-wide-p%02d.jsonl", n))
        try Data(text.utf8).write(to: url)
        return url
    }

    private func build(_ parts: [URL], note: String? = nil, model: String = "iPhone15,2", day: String = "20270115", into: String = "out") throws -> URL {
        try HandRecordingArchive.build(parts: parts, day: day, deviceModel: model, osVersion: "26.1", appVersion: "1.2.0 (36)", note: note,
                                       into: root.appendingPathComponent(into, isDirectory: true))
    }

    func testTheArchiveHoldsTheManifestAndThePartsInOrderWithoutTheTimeOfDay() throws {
        let zip = try build([try part(1, "one\n"), try part(2, "second\n")], note: "fast waves\u{0}")
        XCTAssertNotNil(zip.lastPathComponent.range(of: #"^afterglow-hands-20270115-[0-9a-f]{8}\.zip$"#, options: .regularExpression), zip.lastPathComponent)
        let data = try Data(contentsOf: zip)
        let entries = try StoredZip.entries(of: data)
        XCTAssertEqual(entries.map(\.name), ["afterglow-hands/manifest.json", "afterglow-hands/hands-p01.jsonl", "afterglow-hands/hands-p02.jsonl"])
        XCTAssertNil(data.range(of: Data("081500".utf8)), "the phone's file names hold the time of day; the archive does not")
        let manifest = try JSONDecoder().decode(HandRecordingManifest.self, from: try StoredZip.data(of: entries[0], in: data))
        XCTAssertEqual(manifest.recordedOn, "2027-01-15")
        XCTAssertEqual(manifest.note, "fast waves")
        XCTAssertEqual(manifest.files.map(\.bytes), [4, 7])
    }

    func testTheManifestHasNoOtherKeysAndIsPlainAboutWhatIsInside() throws {
        let m = HandRecordingManifest(day: "20270115", deviceModel: "iPhone15,2", osVersion: "26.1", appVersion: "1.2.0", note: "n", files: [.init(name: "a", bytes: 1, what: "b")])
        func keys(_ x: Any) -> Set<String> {
            if let d = x as? [String: Any] { return Set(d.keys).union(d.values.flatMap { keys($0) }) }
            if let a = x as? [Any] { return Set(a.flatMap { keys($0) }) }
            return []
        }
        XCTAssertEqual(keys(try JSONSerialization.jsonObject(with: try m.encoded())), HandRecordingManifest.allowedKeys)
        let captured = m.captured.joined(separator: " ").lowercased(), out = m.notIncluded.joined(separator: " ").lowercased()
        for word in ["21 points", "head", "pinch", "model", "ios version", "camera"] { XCTAssertTrue(captured.contains(word), word) }
        for word in ["images", "audio", "name", "serial", "map", "wi-fi"] { XCTAssertTrue(out.contains(word), word) }
    }

    func testNothingOfAMachineOrAnOddNameGetsIn() throws {
        let zip = try build([try part(1, "x")], model: "someones-mac.local", day: "../../x")
        XCTAssertTrue(zip.lastPathComponent.hasPrefix("afterglow-hands-unknown-"))
        let data = try Data(contentsOf: zip)
        let manifest = try JSONDecoder().decode(HandRecordingManifest.self, from: try StoredZip.data(of: try StoredZip.entries(of: data)[0], in: data))
        XCTAssertEqual(manifest.deviceModel, "unknown")
        XCTAssertEqual(manifest.recordedOn, "unknown")
    }

    func testTheSameRecordingAlwaysGetsTheSameNameAndAnotherOneDoesNot() throws {
        let a = try part(1, "one"), b = try part(2, "two")
        XCTAssertEqual(try build([a], into: "x").lastPathComponent, try build([a], note: "again", into: "y").lastPathComponent)
        XCTAssertNotEqual(try build([a]).lastPathComponent, try build([b]).lastPathComponent)
        XCTAssertNotEqual(try build([a]).lastPathComponent, try build([a, b]).lastPathComponent)
    }

    func testNoPartsOrAMissingPartBuildsNothing() {
        XCTAssertThrowsError(try build([]))
        XCTAssertThrowsError(try build([root.appendingPathComponent("gone.jsonl")]))
    }
}
