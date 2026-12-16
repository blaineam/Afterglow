import XCTest
import Metal
@testable import Afterglow

/// The Photos fetches open the photo library over XPC the first time and block for a second or
/// more (Hopps hang, 1.0.3 (11)); they must never run on the main thread.
final class MediaLibraryTests: XCTestCase {
    @MainActor func testAlbumsAreFetchedOffTheMainThread() async throws {
        let library = MediaLibrary(device: try XCTUnwrap(MTLCreateSystemDefaultDevice()))
        let ranOnMain = LockedValue<Bool?>(nil)
        library.albumSource = {
            ranOnMain.value = Thread.isMainThread
            Thread.sleep(forTimeInterval: 0.3)   // the library opening
            return []
        }
        // The main actor has to keep turning while the fetch blocks.
        var ticks = 0
        let ticker = Task { @MainActor in
            while !Task.isCancelled { ticks += 1; try? await Task.sleep(nanoseconds: 20_000_000) }
        }
        _ = await library.loadAlbums()
        ticker.cancel()
        XCTAssertEqual(ranOnMain.value, false, "the albums fetch ran on the main thread")
        XCTAssertGreaterThan(ticks, 5, "the main actor stalled while the albums were fetched")
    }
}
