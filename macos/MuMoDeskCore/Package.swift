// swift-tools-version: 6.0
// Swift face of crates/lumadesk-core. Run scripts/build-macos-ffi.sh first: it generates the
// xcframework and the Swift sources this package builds.
import PackageDescription

let package = Package(
    name: "MuMoDeskCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "MuMoDeskCore", targets: ["MuMoDeskCore"]),
    ],
    targets: [
        .binaryTarget(name: "MuMoDeskCoreFFI", path: "MuMoDeskCoreFFI.xcframework"),
        .target(name: "MuMoDeskCore", dependencies: ["MuMoDeskCoreFFI"]),
        .testTarget(name: "MuMoDeskCoreTests", dependencies: ["MuMoDeskCore"]),
    ]
)
