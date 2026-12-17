import XCTest
@testable import Afterglow

/// The Photos fetches behind the album list are synchronous XPC round trips that take a second or
/// two on a big library; run on the main thread they hang the app (Hopps hang report 07bfcbcd).
final class MediaLibraryTests: XCTestCase {
    /// The album list is read off the main thread, and still comes back to the caller.
    @MainActor func testAlbumFetchRunsOffTheMainThread() async throws {
        let ranOnMain = LockedValue<Bool?>(nil)
        let album = MediaAlbum(id: "a", title: "A", count: 1, collection: nil)
        let library = MediaLibrary(device: try XCTUnwrap(MTLCreateSystemDefaultDevice()), albumSource: {
            ranOnMain.value = Thread.isMainThread
            return [album]
        })
        let result = await library.albums()
        XCTAssertEqual(result.map(\.id), ["a"])
        XCTAssertEqual(ranOnMain.value, false, "the Photos fetch ran on the main thread")
    }
}
