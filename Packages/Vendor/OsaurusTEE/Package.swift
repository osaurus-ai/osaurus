// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "OsaurusTEE",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "OsaurusTEE", targets: ["OsaurusTEE"]),
    ],
    targets: [
        .binaryTarget(name: "OsaurusTEEFFI", path: "OsaurusTEEFFI.xcframework"),
        .target(
            name: "OsaurusTEE",
            dependencies: ["OsaurusTEEFFI"],
            path: "Sources/OsaurusTEE"
        ),
        .testTarget(
            name: "OsaurusTEETests",
            dependencies: ["OsaurusTEE"],
            path: "Tests/OsaurusTEETests",
            resources: [.copy("Fixtures")]
        ),
    ]
)
