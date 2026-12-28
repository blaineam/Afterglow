// swift-tools-version: 6.2
import PackageDescription

// The player for a computer's screen: the connection to `streamer/` (its wire format is in
// docs/STREAMING.md), lost packets repaired, frames decoded and sound played. Apple's own
// frameworks only, and no interface, so all of it runs under `swift test` on a Mac against the
// real streamer. What the viewer shows lives in app/Afterglow/Stream.
let package = Package(
    name: "AfterglowStream",
    platforms: [.iOS(.v26), .macOS(.v14)],
    products: [.library(name: "AfterglowStream", targets: ["AfterglowStream"])],
    targets: [
        .target(name: "AfterglowStream"),
        .testTarget(name: "AfterglowStreamTests", dependencies: ["AfterglowStream"]),
    ]
)
