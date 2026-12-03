// swift-tools-version: 6.1

import PackageDescription

// AetherEngine with its optional components turned on, re-exported for the apps. XcodeGen can't set
// a package's traits, so the apps depend on this package instead, the way AetherEngine's docs suggest
// (docs/installation.md, "Optional components").
//
// The default build, and the one public releases use. Packages/AetherEngineHeights is the same with
// TrueHD Atmos and DTS:X height channels added, chosen with HEIGHT_CHANNELS=on (scripts/make-ipa.sh).
//
// - DolbyVisionFelCurves: the curve fold. A Profile 7 FEL source's enhancement layer is folded into the
//   Profile 8.1 RPU on the native route, leaving every evaluation of the mapping to Apple's licensed
//   decoder; used as fallback when dual-layer composition is off.
// - DualLayerDolbyVision: the engine's own Profile 7 FEL dual-layer composer (opt-in at load time via
//   LoadOptions.preferDualLayerDolbyVision).
//
// These components may be subject to third-party patent licensing; whoever builds and distributes the
// app with them is responsible for their own licensing.
let package = Package(
    name: "AetherEngineFeatures",
    platforms: [
        .iOS(.v18),
        .tvOS(.v18),
    ],
    products: [
        .library(name: "AetherEngineFeatures", targets: ["AetherEngineFeatures"]),
    ],
    dependencies: [
        .package(
            url: "https://github.com/superuser404notfound/AetherEngine",
            exact: "7.78.0",
            traits: ["DolbyVisionFelCurves", "DualLayerDolbyVision"]
        ),
        // libass, for ASS and SSA subtitles drawn as styled (MIT; libass ISC, with FreeType,
        // HarfBuzz, FriBidi and fontconfig), prebuilt for iOS and tvOS.
        .package(url: "https://github.com/mihai8804858/swift-libass", exact: "1.4.0"),
    ],
    targets: [
        .target(
            name: "AetherEngineFeatures",
            dependencies: [
                .product(name: "AetherEngine", package: "AetherEngine"),
                .product(name: "SwiftLibass", package: "swift-libass"),
            ]
        ),
    ]
)
