// swift-tools-version: 6.0
import PackageDescription

// Native on-device INT4 speech recognition engine from dkaraush/tinyasr
// (Apache 2.0), packaged as a watchOS static XCFramework + Swift wrapper
// exporting the `TinyASR` module for parity with `muesli-ios/Packages/TinyASR`.
// Rebuild with scripts/build-tinyasr-watch-xcframework.sh.
let package = Package(
    name: "TinyASRWatch",
    platforms: [
        .watchOS(.v10),
        .macOS(.v14),
    ],
    products: [
        .library(name: "TinyASR", targets: ["TinyASR"]),
    ],
    targets: [
        .binaryTarget(
            name: "CTinyASR",
            path: "TinyASRWatch.xcframework"
        ),
        .target(
            name: "TinyASR",
            dependencies: ["CTinyASR"],
            path: "Sources/TinyASR",
            linkerSettings: [
                .linkedLibrary("z"),
            ]
        ),
    ]
)
