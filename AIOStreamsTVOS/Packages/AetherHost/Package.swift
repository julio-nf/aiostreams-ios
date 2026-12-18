// swift-tools-version: 6.1

import PackageDescription

/*
 * AetherEngine, for the app to link, pinned to one commit: the engine ships
 * its FFmpeg build with it, and the app is tested against one.
 *
 * The commit is the app's fork's `main` (mickey2266/AetherEngine, efe29cc2):
 * upstream's main after 7.83.1 (700ee764, unreleased) with the fork's own commits
 * below merged in (their hashes on `aiostreams-7.83.0` in brackets). Since 7.83.1
 * upstream fixes a second seek while the first still loads on the software path,
 * reads the audio route off the main thread (AE#1287), decodes seek-bar stills
 * faster and fixes RealVideo timestamps (FFmpegBuild 4.1.4). 7.83.1 lets Play/Pause
 * resume during the Atmos stream's pause grace (AE#1284) and restarts the reader at
 * the gap after a seek onto cached video (PR #1282). 7.82.0 lets the
 * fill area fit the view, adds EWA Lanczos upscaling and keeps Atmos heights
 * under night mode and dialogue lift; 7.83.0 adds opt-in per-load VOD start and
 * seek options, a declared picture area, projection, recording from behind the
 * live edge, starts and seeks sooner on slow links (an adaptive forward limit
 * among them), finishes SD upscaling with Lanczos-3 instead of MetalFX, and
 * moves to FFmpegBuild 4.1.3. No public symbol the app uses changed.
 * - 034f8cd6 (a9db7db1): the engine's software player (interlaced H.264 and the like)
 *   labelled 7.1 MPEG_7_1_C, which put the side and rear surrounds in each
 *   other's speakers; it now labels it WAVE_7_1 (Dolby's TrueHD 7.1 channel
 *   check on a Samsung HW-Q990F). The AVPlayer route's FLAC bridge was right
 *   as upstream has it.
 * - d68844d9 (c219a4b8): for remuxes, a 64 MB read-ahead window and 128 MB ranges (were
 *   16 MB and 32 MB); a connection the reader waits on for 8 s below the
 *   video's mean rate is replaced (3 in a row, then the check rests 2
 *   minutes); `confirmsAtmosOnHeldSourceConnection`, so the Atmos
 *   confirmation runs on the held connection the app uses by default.
 * - 75a4d668 (7fd1e222): the silent Atmos stream the engine plays beside a rendered
 *   TrueHD Atmos or DTS:X bed stops while the picture-in-picture window
 *   shows, as the bed played nothing in the window beside it.
 * - 0b2de1c8 (12973216): a forward seek past the read-ahead is read through the live
 *   connection up to what the link delivers in a new request's first-byte time
 *   (8 to 32 MB, was a fixed 8 MB), where upstream's adaptive limit doesn't pick a
 *   shorter one; `prefetchLandings(atSeconds:)`, which holds
 *   the bytes a skip lands on ahead of the skip, from the page's skip segments.
 * - 0596e81a (5494e53a): a VOD `.m3u8` / `.m3u` whose loopback open fails, for any
 *   reason but the origin's refusal, takes the AE#154 reroute onto AVPlayer. Apple's trailer CDN
 *   (play-edge.itunes.apple.com) answers its playlist differently each time, so the reader caught it
 *   "answering byte ranges with other bytes" (or FFmpeg read invalid data) before it saw `#EXTM3U`.
 * Back to an upstream version once those are released there.
 *
 * TrueHD Atmos and DTS:X object rendering (`TrueHDObjectAudio`,
 * `DTSXObjectAudio`) are built in, for the page's Object audio switch (off by
 * default, `AetherPlayer.options`); TrueHD brings LibTrueHD with it. Without
 * the switch the app plays TrueHD and DTS-HD as 7.1 PCM, as Infuse does.
 * `DolbyVisionFelCurves` is built in too, for the page's Dolby Vision profile 7
 * FEL switch (off by default, `AetherPlayer.options`): the engine's fold of a
 * FEL enhancement layer into the profile 8.1 curves is on by default with that
 * trait, so the app turns it off unless the switch is on. `DualLayerDolbyVision`
 * is built in for the page's Dual-layer Dolby Vision switch (`preferDualLayerDolbyVision`).
 * Still reshaping stays off. XcodeGen can't set a package's traits, which is why this package exists.
 */
let package = Package(
    name: "AetherHost",
    platforms: [.tvOS("17.4")],
    products: [
        .library(name: "AetherHost", targets: ["AetherHost"]),
    ],
    dependencies: [
        .package(url: "https://github.com/mickey2266/AetherEngine", revision: "efe29cc2de9a2c17527a13e80ceefdc597de8d31",
                 traits: ["TrueHDObjectAudio", "DTSXObjectAudio", "DolbyVisionFelCurves", "DualLayerDolbyVision"]),
    ],
    targets: [
        .target(
            name: "AetherHost",
            dependencies: [.product(name: "AetherEngine", package: "AetherEngine")]
        ),
    ]
)
