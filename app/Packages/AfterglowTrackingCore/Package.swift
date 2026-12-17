// swift-tools-version: 6.2
import PackageDescription

// The hand and tracking maths of Afterglow XR, free of Vision, ARKit, AVFoundation, UIKit and
// pixel buffers, with time passed in, so it runs under plain `swift test` on the host with no
// Simulator. Plan: docs/plans/hand-tracking.md and docs/plans/simulation-loop.md.
//
// HandSim and handeval are host tools (a seeded synthetic hand rig, a Vision-like error model,
// scenarios and metrics) and are never linked into the app: the app depends on the library
// product only.
let package = Package(
    name: "AfterglowTrackingCore",
    platforms: [.iOS(.v26), .macOS(.v14)],
    products: [.library(name: "AfterglowTrackingCore", targets: ["AfterglowTrackingCore"])],
    targets: [
        .target(name: "AfterglowTrackingCore"),
        .target(name: "HandSim", dependencies: ["AfterglowTrackingCore"]),
        .executableTarget(name: "handeval", dependencies: ["HandSim"]),
        // Resources/ holds the committed golden trace; tests read it by path, so it is excluded from the target.
        .testTarget(name: "AfterglowTrackingCoreTests", dependencies: ["AfterglowTrackingCore"], exclude: ["Resources"]),
        .testTarget(name: "HandSimTests", dependencies: ["HandSim", "AfterglowTrackingCore"]),
    ]
)
