// swift-tools-version: 6.1

import PackageDescription

/*
 * AIOStreams' torrent and usenet engine (Engine/), which the Android and desktop apps run inside
 * them for their own player: the page's streams open on it and play from a loopback address.
 * AIOEngineFFI.xcframework is its Rust build, which scripts/build-engine.sh writes here (git-ignored),
 * so run that before Xcode resolves this package. EngineHost is the Swift side of its C functions.
 */
let package = Package(
    name: "AIOEngine",
    platforms: [.tvOS("17.4")],
    products: [
        .library(name: "AIOEngine", targets: ["AIOEngine"]),
    ],
    targets: [
        .binaryTarget(name: "AIOEngineFFI", path: "AIOEngineFFI.xcframework"),
        .target(name: "AIOEngine", dependencies: ["AIOEngineFFI"]),
    ]
)
