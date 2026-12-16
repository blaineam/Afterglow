// swift-tools-version: 6.2
import PackageDescription

// The hand and tracking maths of Afterglow XR, free of Vision, ARKit, AVFoundation, UIKit and
// pixel buffers, with time passed in, so it runs under plain `swift test` on the host with no
// Simulator. Plan: docs/plans/hand-tracking.md and docs/plans/simulation-loop.md.
let package = Package(
    name: "AfterglowTrackingCore",
    platforms: [.iOS(.v26), .macOS(.v14)],
    products: [.library(name: "AfterglowTrackingCore", targets: ["AfterglowTrackingCore"])],
    targets: [
        .target(name: "AfterglowTrackingCore"),
        .testTarget(name: "AfterglowTrackingCoreTests", dependencies: ["AfterglowTrackingCore"]),
    ]
)
