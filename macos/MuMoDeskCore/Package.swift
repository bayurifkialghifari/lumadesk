// swift-tools-version: 6.0
// MuMoDeskCore: Swift face of crates/lumadesk-core. Run scripts/build-macos-ffi.sh first: it
// generates the xcframework and the Swift sources this target builds.
// MuMoDeskEngine: native media decoding, editing, and (later) overlay rendering on top of it.
import PackageDescription

let package = Package(
    name: "MuMoDeskCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "MuMoDeskCore", targets: ["MuMoDeskCore"]),
        .library(name: "MuMoDeskEngine", targets: ["MuMoDeskEngine"]),
        .executable(name: "MuMoDeskOverlayDemo", targets: ["MuMoDeskOverlayDemo"]),
    ],
    targets: [
        .binaryTarget(name: "MuMoDeskCoreFFI", path: "MuMoDeskCoreFFI.xcframework"),
        .target(name: "MuMoDeskCore", dependencies: ["MuMoDeskCoreFFI"]),
        .target(name: "MuMoDeskEngine", dependencies: ["MuMoDeskCore"]),
        .executableTarget(
            name: "MuMoDeskOverlayDemo", dependencies: ["MuMoDeskEngine", "MuMoDeskCore"]),
        .testTarget(name: "MuMoDeskCoreTests", dependencies: ["MuMoDeskCore"]),
        .testTarget(name: "MuMoDeskEngineTests", dependencies: ["MuMoDeskEngine", "MuMoDeskCore"]),
    ]
)
