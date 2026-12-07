// swift-tools-version: 6.0
import PackageDescription

// The speech engine (tinyasr, Rust) is linked as a prebuilt static library:
// run `make engine` once to produce build/TinyASR.xcframework before `swift build`.
let package = Package(
    name: "Balachka",
    platforms: [.macOS(.v15)],
    targets: [
        .binaryTarget(name: "CTinyASR", path: "build/TinyASR.xcframework"),
        .target(name: "BalachkaCore", dependencies: ["CTinyASR"]),
        .executableTarget(name: "Balachka", dependencies: ["BalachkaCore"]),
        .executableTarget(name: "balachka-bench", dependencies: ["BalachkaCore"]),
        .testTarget(name: "BalachkaCoreTests", dependencies: ["BalachkaCore"]),
    ]
)
