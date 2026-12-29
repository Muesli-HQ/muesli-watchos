// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WatchShared",
    platforms: [
        .watchOS(.v10),
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(name: "WatchShared", targets: ["WatchShared"])
    ],
    targets: [
        .target(
            name: "WatchShared",
            path: "Packages/WatchShared/Sources/WatchShared"
        ),
        .testTarget(
            name: "WatchSharedTests",
            dependencies: ["WatchShared"],
            path: "Packages/WatchShared/Tests/WatchSharedTests"
        )
    ]
)
