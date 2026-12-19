// swift-tools-version: 6.2
import PackageDescription

// The 6DoF tracker of Afterglow XR. Plan: docs/plans/own-6dof-tracker.md.
//
// AGVio is the portable C++17 core behind a flat C ABI (include/ag_vio.h): no Apple or Android
// headers, no I/O, no clock. CMakeLists.txt builds the same sources for Linux and the NDK.
// VioSim and vioeval are host tools (the seeded visual-inertial simulator, the trace format,
// replay, metrics and the scorer) and are never linked into the app; VioRender is the
// simulator's image renderer (C++ for speed), host tooling too.
let package = Package(
    name: "AfterglowVIO",
    platforms: [.iOS(.v26), .macOS(.v14)],
    // VioSim is a product only so the app seam's host tests (app/Packages/AfterglowPoseSeam) can
    // check that a phone recording reads back; the app itself links AGVio alone.
    products: [.library(name: "AGVio", targets: ["AGVio"]), .library(name: "VioSim", targets: ["VioSim"])],
    targets: [
        .target(
            name: "AGVio",
            path: ".",
            exclude: ["CMakeLists.txt", "README.md", "CHANGELOG.md", "Baselines", "swift", "Tests"],
            sources: ["src"],
            publicHeadersPath: "include",
            // -O2 in every configuration: the filters are the tests' run time, and the tests then run the code that ships.
            cxxSettings: [.unsafeFlags(["-O2", "-Wall", "-Wextra", "-Wconversion", "-Werror", "-fno-exceptions", "-fno-rtti", "-ffp-contract=off"])]
        ),
        // The simulator's image renderer (host tooling, C++ for speed; never in the app).
        .target(
            name: "VioRender",
            dependencies: ["AGVio"],
            path: "swift/VioRender",
            publicHeadersPath: "include",
            cxxSettings: [.unsafeFlags(["-O2", "-Wall", "-Wextra", "-Wconversion", "-Werror", "-fno-exceptions", "-fno-rtti", "-ffp-contract=off"])]
        ),
        .target(name: "VioSim", dependencies: ["AGVio", "VioRender"], path: "swift/VioSim"),
        .executableTarget(name: "vioeval", dependencies: ["VioSim"], path: "swift/vioeval"),
        // The front-end's internal pieces as C functions, for the unit tests only.
        .target(
            name: "FrontEndProbe",
            dependencies: ["AGVio"],
            path: "Tests/FrontEndProbe",
            publicHeadersPath: "include",
            cxxSettings: [.unsafeFlags(["-O2", "-Wall", "-Wextra", "-Wconversion", "-Werror", "-fno-exceptions", "-fno-rtti", "-ffp-contract=off"])]
        ),
        // Resources/ holds the committed golden trace; tests read it by path.
        .testTarget(name: "VioSimTests", dependencies: ["VioSim", "AGVio", "FrontEndProbe"], path: "Tests/VioSimTests", exclude: ["Resources"]),
    ],
    cxxLanguageStandard: .cxx17
)
