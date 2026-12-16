// swift-tools-version: 6.1

import PackageDescription

// AetherEngine with its optional components turned on, height channels included, re-exported for the
// apps under the same module name as Packages/AetherEngineFeatures, so their code is the same either way.
// Chosen with HEIGHT_CHANNELS=on (scripts/make-ipa.sh); public releases leave it off. XcodeGen can't set
// a package's traits, so the apps depend on this package instead, the way AetherEngine's docs suggest
// (docs/installation.md, "Optional components").
//
// - TrueHDObjectAudio: TrueHD Atmos with its height channels (LoadOptions.objectAudioRendering).
// - DTSXObjectAudio: DTS:X with its height channels (the same option).
// - DolbyVisionFelCurves: the curve fold. A Profile 7 FEL source's enhancement layer is folded into the
//   Profile 8.1 RPU on the native route, leaving every evaluation of the mapping to Apple's licensed
//   decoder; on whenever built in.
//
// DualLayerDolbyVision, the engine's own FEL composer, stays off on purpose: it evaluates the RPU's
// MMR prediction and the enhancement layer itself, steps covered by live Dolby patents, and the engine
// recommends the curve fold over it for any distributed app.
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
            // Mickey's fork, as AIOStreamsTVOS plays through: AetherEngine 7.83.1 with his streaming
            // and audio fixes (its aiostreams-7.83.1 branch).
            url: "https://github.com/mickey2266/AetherEngine",
            revision: "0596e81aa28f93a669f6298daf162e25f361c484",
            traits: ["TrueHDObjectAudio", "DTSXObjectAudio", "DolbyVisionFelCurves"]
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
