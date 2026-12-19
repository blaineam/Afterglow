// swift-tools-version: 6.2
import PackageDescription

// The app side of the pose-source seam (plan docs/plans/own-6dof-tracker.md, M1): which source
// gives the head pose, the pure parts of head prediction and floor choice lifted out of the app,
// the bridge from platform samples (CoreMotion and camera conventions) to the tracker core's C
// ABI, and the camera+IMU trace writer. Foundation and simd only (no ARKit, AVFoundation,
// CoreMotion or UIKit), with time passed in, so all of it runs under plain `swift test` on the
// host with no Simulator. The capture code that feeds it lives in app/Afterglow/Tracking.
//
// The portable core (core/vio, C++ behind a C ABI) stays free of Apple APIs; this package is the
// Apple-side adapter and is not part of the core.
let package = Package(
    name: "AfterglowPoseSeam",
    platforms: [.iOS(.v26), .macOS(.v14)],
    products: [.library(name: "AfterglowPoseSeam", targets: ["AfterglowPoseSeam"])],
    dependencies: [.package(name: "AfterglowVIO", path: "../../../core/vio")],
    targets: [
        .target(name: "AfterglowPoseSeam", dependencies: [.product(name: "AGVio", package: "AfterglowVIO")]),
        .testTarget(name: "AfterglowPoseSeamTests", dependencies: [
            "AfterglowPoseSeam",
            .product(name: "AGVio", package: "AfterglowVIO"),
            .product(name: "VioSim", package: "AfterglowVIO"),
        ]),
    ]
)
