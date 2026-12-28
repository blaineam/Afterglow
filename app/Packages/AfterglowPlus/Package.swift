// swift-tools-version: 6.2
import PackageDescription

// The rules of Afterglow Plus, the paid tier: what it holds, who has it, the weekly allowance of
// WebXR experiences without it, which places come free, the WebXR catalog's file, and when the
// plans may come up (never inside the viewer). Foundation only, with time passed in, so all of it
// runs under plain `swift test` on the host. StoreKit, the panels and the plans' screen are in
// app/Afterglow/Plus.
let package = Package(
    name: "AfterglowPlus",
    platforms: [.iOS(.v26), .macOS(.v14)],
    products: [.library(name: "AfterglowPlus", targets: ["AfterglowPlus"])],
    targets: [
        .target(name: "AfterglowPlus"),
        .testTarget(name: "AfterglowPlusTests", dependencies: ["AfterglowPlus"]),
    ]
)
