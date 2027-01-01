import XCTest
@testable import AfterglowTrackingCore

/// Which recording "send the last one" sends.
final class TraceStoreSessionTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sessions-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func put(_ stamp: String, _ part: Int, bytes: Int = 10) throws {
        let name = TraceStore.fileName(stem: TraceStore.fileStem(stamp: stamp, device: "iPhone15,2", source: "wide"), part: part)
        try Data(repeating: 0x41, count: bytes).write(to: dir.appendingPathComponent(name))
    }

    func testItIsTheNewestWithAllItsPartsInOrder() throws {
        XCTAssertNil(TraceStore.latestSession(in: dir))
        try put("20270114-235959", 1)
        for part in [10, 2, 1] { try put("20270115-081500", part) }
        let s = try XCTUnwrap(TraceStore.latestSession(in: dir))
        XCTAssertEqual(s.day, "20270115")
        XCTAssertEqual(s.parts.compactMap { TraceStore.parse(name: $0.lastPathComponent)?.part }, [1, 2, 10])
    }

    func testTheOneBeingWrittenIsNotSentAndAnEmptyOneIsPassedOver() throws {
        try put("20270115-081500", 1)
        try put("20270115-090000", 1, bytes: 0)
        try put("20270115-100000", 1)
        let busy = "handtrace-20270115-100000-iPhone15-2-wide-p02.jsonl"
        XCTAssertEqual(TraceStore.latestSession(in: dir, writing: busy)?.parts.map(\.lastPathComponent), ["handtrace-20270115-081500-iPhone15-2-wide-p01.jsonl"])
    }
}
