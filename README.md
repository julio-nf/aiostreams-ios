# AIOStreams for iOS/iPadOS and Apple TV

An unofficial iPhone, iPad and Apple TV port of the [AIOStreams](https://github.com/Viren070/AIOStreams) app, playing through [AetherEngine](https://github.com/superuser404notfound/AetherEngine) ([mickey2266's fork](https://github.com/mickey2266/AetherEngine)). The Apple TV app is [mickey2266's AIOStreamsTVOS](https://github.com/mickey2266/AIOStreamsTVOS), in `AIOStreamsTVOS/`.

Questions, help and release announcements: **[join the Discord](https://discord.gg/4VCWA3GnE)**.

### iPhone and iPad

<p>
  <img src="docs/screenshots/iphone-home.jpg" width="24%" alt="iPhone home">
  <img src="docs/screenshots/iphone-show.jpg" width="24%" alt="A show on iPhone">
  <img src="docs/screenshots/iphone-movie.jpg" width="24%" alt="A movie on iPhone">
  <img src="docs/screenshots/iphone-versions.jpg" width="24%" alt="Versions on iPhone">
</p>
<p>
  <img src="docs/screenshots/ipad-home.jpg" width="49%" alt="iPad home">
  <img src="docs/screenshots/ipad-show.jpg" width="49%" alt="A show on iPad">
</p>

The iPhone and iPad app resizes: Split View and Slide Over on iPad, and iPhone Duo's inner and outer displays and Split View. To use all of the Duo's inner display, it needs building with Xcode 27.1 or later: the workflow builds on GitHub's `xcode-27` runner image for that, and Run workflow can still choose `macos-26`.

The screenshots come from Apple's simulators connected to a demo server, `tools/demo-server`. Its catalogue is real films and shows that anyone may show: public domain classics and the Blender Foundation's Creative Commons open movies. Their artwork is credited in [`tools/demo-server/CREDITS.md`](tools/demo-server/CREDITS.md). To retake them, run the **Screenshots** workflow from the Actions tab, or `scripts/screenshots.sh` on a Mac.

It follows the design of the official Android and desktop apps, which are a web view over a native player. Their source is public under AGPL-3.0, so this port builds from that source rather than from the APK.

- The page is AIOStreams' own web app (`packages/web`, standalone build). It draws every screen and the player's controls.
- The page talks to the app through `window.aiostreamsApp`, the same bridge (protocol 2) the Android and desktop apps use. The page itself is almost unchanged: `web/ios-host.patch` adds one small host (`platform: 'ios'`) so the page knows it's on iOS.
- The video is drawn by AetherEngine beneath a transparent `WKWebView`. AetherEngine replaces mpv and ExoPlayer and brings FFmpeg demuxing, VideoToolbox and dav1d decoding, HDR10, HDR10+, Dolby Vision and HLG, and Atmos.
- The engine leaves subtitle drawing to the app. A native layer between the video and the page draws them, in the style chosen in the page's subtitle settings.
- Settings → Subtitles → **Font file** takes a .ttf or .otf from Files. The app keeps it in its own storage and registers it for itself alone, and subtitles draw in it, in Picture in Picture too. ASS subtitles keep their own fonts unless **Override styled** is on.
- The app plays haptic feedback for the page, through the system's own generators (`Haptics.swift`): a tick as a choice changes, a tap as a press lands, and success, warning or error for outcomes, where iOS's own apps give one. A script watches the page for them; Settings → Interface → **Haptic feedback** turns it off, and it follows System Haptics in the iPhone's settings.
- Live TV keeps a channel on disk from when it was tuned to, so it can be paused, rewound and fast forwarded, with a seek bar over what is kept and Go live to get back. Settings → Player → Live TV → **Rewind** sets how far back (Off to 2 hours, a half hour by default); the engine keeps it within a quarter of the free space. A long press on a channel in the guide or the channel list offers **Watch live**, and **Play from the start** for a programme on now that its channel keeps as catch-up; one played from its start keeps playing behind the channel while it's still on air, asking the provider for what has been recorded since, and goes on to the live channel when it reaches now. A catch-up that breaks off is asked for again from where it was, skipping a minute past a stretch the provider can't send, and a seek lands on its second, the added subtitles and picks kept, as on the Apple TV.

```
┌──────────────────────────────┐
│ WKWebView (transparent)      │  aiostreams://localhost/  ← bundled web app
│   window.aiostreamsApp  ⇅    │  JSON messages: player-load, player-state, …
├──────────────────────────────┤
│ SubtitleOverlayView          │  engine.subtitleCues @ clock.sourceTime
├──────────────────────────────┤
│ AetherPlayerView             │  AetherEngine
└──────────────────────────────┘
```

## Getting an IPA

You need macOS to build it; this repository has no prebuilt binary. Either:

**GitHub Actions (no Mac needed).** Push this repository to GitHub. The `Build IPA` workflow runs on a `macos-26` runner and uploads `AIOStreams.ipa` and the Apple TV app's `AIOStreams-tvOS.ipa` as workflow artifacts. Pushing a `v*` tag also attaches them to a release.

**Locally on a Mac** with Xcode 27 (26.3 is AetherEngine's best-effort floor), Node 24, pnpm 11 and XcodeGen:

```bash
brew install xcodegen
```

```bash
scripts/make-ipa.sh
```

The app's version comes from the release tags: a build of the commit tagged `v0.2.8` is 0.2.8, and the build number is the commit count. Set `APP_VERSION` or `BUILD_NUMBER` to override them. The script needs the full history and tags (not a shallow clone).

**AltStore and SideStore.** Add this source to get the iPhone and iPad app and its updates in the app:

```
https://raw.githubusercontent.com/wizaarddlabs/aiostreams-applebuilds/altstore/altstore.json
```

It's kept on the `altstore` branch, updated once each release's IPAs are attached (each release also attaches it), listing every release from v0.2.10 on. Apple TV isn't in it: neither installs on tvOS.

**Apple TV sideloaders (ATVLoadly, FlareStore).** Add this source for the Apple TV app, in the same format, listing the latest release's tvOS IPA:

```
https://raw.githubusercontent.com/wizaarddlabs/aiostreams-applebuilds/altstore/altstore-tvos.json
```

The IPA is unsigned. Sign it when you install it with AltStore, SideStore, Sideloadly, or your own developer certificate. With a free Apple ID, apps expire after 7 days and must be refreshed.

To run it from Xcode instead, run `scripts/build-web.sh`, then `xcodegen generate`, open `AIOStreams.xcodeproj`, choose your team under Signing, and run it on a device.

## What maps to what

| Page message | iOS app |
| --- | --- |
| `player-load` (url, headers, start, languages) | `engine.load(url:startPosition:options:)` with `httpHeaders`, `isLive`, preferred languages |
| `player-set` (paused, volume, speed, audio, subtitle, delay) | `play`/`pause`, `volume`, `setRate`, `selectAudioTrack`, `selectSubtitleTrack`/`clearSubtitle`, overlay delay |
| `player-seek` | `engine.seek(to:exact:)` |
| `player-subtitle-add`, `subtitle-file` | `addExternalSubtitleTrack` |
| `player-style` (fit, subtitle look) | `videoGravity`, the overlay's style |
| `subtitle-font` (name, base64 data, or none) | `SubtitleFont` keeps and registers it, answered with `subtitle-font` or `error` |
| `player-thumbnail` | `scrubThumbnail(atSeconds:)`, served at `/thumbnail/…` |
| `now-playing`, `media-key` | Now Playing info and lock screen controls |
| `fullscreen` | landscape, no status bar or home indicator |
| `player-state` / `player-tracks` / `player-chapters` / `player-event` / `player-ended` | the engine's published state |

## Apple TV

The Apple TV app is mickey2266's [AIOStreamsTVOS](https://github.com/mickey2266/AIOStreamsTVOS), in `AIOStreamsTVOS/`: the AIOStreams web app on tvOS, with its own patches (`AIOStreamsTVOS/patches/web`), its own build of the torrent and usenet engine, and AetherEngine. Its README explains how it works. The `Build IPA` workflow builds it as `AIOStreams-tvOS.ipa`, as the same version as the iPhone app, under this repository's bundle identifier (`io.github.aiostreams-ios.tv`), so the earlier Apple TV app updates in place to it.

## Not done yet

- **Stats overlay.** mpv's stats pages have no AetherEngine equivalent here.
- **Desktop-only settings.** Cards such as mpv config, video output and audio devices may still show; the app answers each with an empty list.

## Updating

`web/AIOSTREAMS_REF` pins the AIOStreams commit the web app is built from, so the patch applies cleanly. To move to a newer one, change it and check that `git apply` of `web/ios-host.patch` still succeeds. If it doesn't, regenerate the patch. `Packages/AetherEngineFeatures` and `Packages/AetherEngineHeights` pin AetherEngine to a commit of mickey2266's fork.

## Optional AetherEngine components

AetherEngine compiles some components only when a build asks for them, and XcodeGen can't set that itself, so the apps build the engine through a small local package. There are two, with the same module name, so the app code is the same either way:

| Package | Components | Used by |
| --- | --- | --- |
| `Packages/AetherEngineHeights` | Dolby Vision Profile 7 FEL by curve fold (`DolbyVisionFelCurves`), and TrueHD Atmos and DTS:X height channels (`TrueHDObjectAudio`, `DTSXObjectAudio`) | Every build and release unless told otherwise |
| `Packages/AetherEngineFeatures` | The FEL curve fold alone | Builds made with `HEIGHT_CHANNELS=off` |

- **FEL by curve fold:** the enhancement layer is folded into the Profile 8.1 picture on Apple's own video path, which applies it with its licensed decoder. The engine's software dual-layer composer (`DualLayerDolbyVision`), whose steps are covered by Dolby patents, is left off in both. On iPhone and iPad it follows Settings → Player → Video: **Dolby Vision profile 7 FEL**, off by default and shown under **Dolby Vision**, which it needs. With **Dolby Vision** off, Dolby Vision videos play as their HDR10 or HLG picture; profile 5, which has none, stays Dolby Vision.
- **Height channels:** TrueHD Atmos and DTS:X are rendered with their heights. iPhone and iPad play them as Spatial Audio. Needs iOS 26. Without them, these tracks play as their 7.1 channels. On iPhone and iPad they follow **TrueHD Atmos and DTS:X heights** (Settings → Audio → Output, shown with **Channels** on Automatic), on by default. The Apple TV app builds them in too, behind its own Object audio switch.

To build without height channels:

- **Locally:** run `HEIGHT_CHANNELS=off scripts/make-ipa.sh`.
- **On GitHub:** open Actions → Build IPA → Run workflow and untick **Height channels**. The IPA is attached to that run, not to a release.

AetherEngine notes that these components may be subject to third-party patent licensing, which is the responsibility of whoever builds and distributes the app with them.

## Licence

AGPL-3.0, like AIOStreams (`LICENSE`). AetherEngine is LGPL-3.0 with an App Store exception, and is linked statically from mickey2266's fork. FFmpeg is LGPL-2.1+ and is embedded as dynamic frameworks. The engine also compiles in libdovi and Anime4K's line-art kernels, both MIT. The apps' licence screens list them all.

This is an unofficial port, not affiliated with AIOStreams or AetherEngine.
