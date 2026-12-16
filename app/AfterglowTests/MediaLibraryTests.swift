import XCTest
import Metal
@testable import Afterglow

/// The Photos fetch must not run on the main thread: a large library's 360 scan took 250-350 ms
/// of a 1.6 s hang at launch (Places' scan, 2026-12-05).
@MainActor
final class MediaLibraryTests: XCTestCase {
    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool?
        func record() { lock.lock(); value = Thread.isMainThread; lock.unlock() }
        var ranOnMain: Bool? { lock.lock(); defer { lock.unlock() }; return value }
    }

    func testItemsFetchRunsOffTheMainThread() async throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let library = MediaLibrary(device: device)
        let probe = Probe()
        library.itemLoader = { _, _ in probe.record(); return [] }
        let album = MediaAlbum(id: MediaLibrary.threeSixtyId, title: "360°", count: 0, collection: nil)
        _ = await library.items(in: album, limit: 0)
        XCTAssertEqual(probe.ranOnMain, false, "the Photos fetch blocked the main thread")
    }
}
