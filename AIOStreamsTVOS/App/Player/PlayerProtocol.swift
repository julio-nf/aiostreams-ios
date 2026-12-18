import AetherHost
import Foundation

/*
 * The page's player messages, as the desktop and Android apps read them
 * (AIOStreams' packages/android/playback Player.kt). Each field is checked
 * before the player sees it.
 */

struct ProtocolError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

enum SubtitleMode: String {
    case `default`, always, smart, forced, none
}

struct LoadRequest {
    let url: String
    let headers: [String: String]
    let startMs: Double
    /// Plays after the current file rather than in its place.
    let append: Bool
    let audioLanguages: [String]
    let subtitleLanguages: [String]
    let subtitleMode: SubtitleMode
    /// The server says it's live (a Live TV channel's `IsInfiniteStream`). False isn't a promise: an
    /// add-on's stream may be live without saying so, which `LiveHLS` finds out.
    let live: Bool
    /// Drawn in a box of the page from its start (a trailer playing by itself in a card, the hero or a title
    /// page), as the bridge script marks a load the page framed in the same turn (VideoStage). The TV keeps
    /// its mode for it: a muted preview isn't worth the screen blanking for Match Content.
    var framed = false
    /// The page says it's a trailer (patches/web/0067, its `trailer:` sources).
    var pageTrailer = false
    /// Where a trailer plays, as the page's trailer log names it (`home hero "Title"`, patches/web/0162), so
    /// the app's own trailer lines say so too. nil for anything else, or from a page before it sent it.
    var trailerSpot: String? = nil
    /// The title's length from the server (patches/web/0102), which a source read straight through can't
    /// tell (`AetherPlayer.failed`, `LoadOptions.declaredDurationSeconds`). nil when the page sends none.
    var durationMs: Double?
    /// The page says it's a programme from a channel's archive, a catch-up (patches/web/0138, a guide
    /// programme played as an item).
    var pageCatchUp = false

    /**
     * A catch-up: the page says so, or the address is an Xtream archive's (`Timeshift`). It loads as a
     * finished file, not live, so where the player tells video and channels apart (upscaling,
     * `AetherPlayer.options`) it goes with the channels.
     */
    var isCatchUp: Bool { pageCatchUp || Timeshift(url) != nil }

    /// A trailer: the page says so, or it's from YouTube (`YouTube.resolve`), whose streams all come from
    /// googlevideo.com.
    var isTrailer: Bool { pageTrailer || (URL(string: url).map(Self.isTrailerHost) ?? false) }

    static func isTrailerHost(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "googlevideo.com" || host.hasSuffix(".googlevideo.com")
    }

    /**
     * A trailer AVPlayer plays as it is (`AetherPlayer.options`): YouTube's HLS, or an address naming HLS
     * or a container AVFoundation reads. AVPlayer then reads what the file carries, its closed captions
     * included, which the engine's remux to a playlist of its own left out (`CLOSED-CAPTIONS=NONE`). A
     * trailer in Matroska, WebM or the like, which AVPlayer can't open, stays on the engine.
     */
    var playsOnAVPlayer: Bool {
        guard isTrailer, let address = URL(string: url) else { return false }
        return Self.isTrailerHost(address)
            || ["m3u8", "m3u", "mp4", "m4v", "mov"].contains(address.pathExtension.lowercased())
    }
}

/// A track to show, or none at all.
enum Pick: Equatable {
    case track(String)
    case off
}

struct Change {
    var paused: Bool?
    var volume: Double?
    var muted: Bool?
    var speed: Double?
    var audio: Pick?
    var subtitle: Pick?
    var subtitleDelayMs: Double?
}

enum Fit {
    case fit, crop, stretch
}

/// Colours are `#AARRGGBB` or `#RRGGBB`, sizes in mpv's units (a 720-line picture), which the page sends for every app.
struct SubtitleLook {
    let scale: Double
    let bold: Bool
    let color: String
    let outlineColor: String
    let outlineSize: Double
    let shadowSize: Double
    /// One of the page's font names (`SubtitleFonts`), or nil for the system's.
    let font: String?
    let backColor: String
    let box: Bool
    let forceStyle: Bool
    /// Percent of the height from the top where the bottom line sits.
    let position: Double
}

struct Style {
    let fit: Fit
    let subtitles: SubtitleLook
}

/// The settings the page sends that the player applies itself.
struct PlayerSettings: Equatable {
    var hardwareDecoding = true
    /// The page's Dolby Vision switch: off plays the HDR10 / HLG base layer on a Dolby Vision TV too.
    var dolbyVision = true
    /// `auto`, `stereo`, `5.1` or `7.1`.
    var audioChannels = "auto"
    /// The formats the receiver takes, in mpv's `audio-spdif` names: `ac3`, `eac3`, `dts`, `dts-hd`, `truehd`.
    var passthrough: [String] = []
    /// The page's Automatic: whatever the output takes, which on an Apple TV is decided by tvOS.
    var passthroughAuto = false
    var audioDelayMs = 0.0
    /// Gain on the dialogue in dB, 0 for none.
    var dialogueBoost = 0.0
    /// Evens out loud and quiet scenes.
    var nightMode = false
    /// The page's Object audio switch (tvOS only): TrueHD Atmos and DTS:X keep their objects and heights,
    /// rendered into `objectAudioLayout`, instead of playing as their 7.1 (`AetherPlayer.options`).
    var objectAudio = false
    /// The page's Speakers choice under it: 7.1.4 (the default) or 9.1.6, the two beds DTS:X renders into.
    var objectAudioLayout: SpatialSpeakerLayout = .l714
    /// The page's upscaling for what plays (`upscalingOn` in the web app's lib/playback/upscaling.ts): for a
    /// title it takes for anime (an AniList, Kitsu, MyAnimeList or AniDB id on it, its season or its show)
    /// its Anime upscaling, for anything else its Upscale other video (patches/web/0033), or as its
    /// shortcut set it for this video.
    var upscaling = false
    /// The title is anime, by the page's own test above (patches/web/0038): the engine's line-art scaler
    /// (Anime4K) then does the upscaling, which suits drawn content only. Anything else, or a page that
    /// doesn't send it, keeps the automatic scaler.
    var upscalingAnime = false
    /// The page's Dolby Vision profile 7 FEL switch (patches/web/0039): fold such a video's enhancement layer into its curves.
    /// The page sends it false while its Dolby Vision switch is off, and `AetherPlayer.options` checks again.
    var dolbyVisionFel = false
    /// The page's Dual-layer Dolby Vision switch (patches/web/9001): decode and compose both layers of
    /// Profile 7 FEL sources on the GPU (`preferDualLayerDolbyVision`). On by default while Dolby Vision is on.
    var dualLayerDolbyVision = true
    /// The page's HDR10 tone mapping (patches/web/0072): the display peak in nits an HDR10 video brighter
    /// than it is mapped down to, 0 for off (`AetherPlayer.options`).
    var hdrToneMapNits = 0.0
    /// The page's Upscale 1080p video (patches/web/0107), off by default: SDR 1080p video upscaled to a 4K
    /// display with Lanczos-3 on the engine's software player (`upscalesFullHDVideo`). Not live channels,
    /// which have a switch of their own (`upscalingLive`).
    var upscalingFullHD = false
    /// The page's Upscale live channels (patches/web/0107), off by default: a live channel gets both upscaling
    /// stages, super resolution then Lanczos-3 for SD and Lanczos-3 above it up to 1080p, whatever the other
    /// upscaling switches say,
    /// from the next channel tuned to (`AetherPlayer.options`).
    var upscalingLive = false
    /// The page's subtitle brightness over HDR video (AIOStreams' own, sent by patches/web/0126), this device's
    /// own: how bright subtitles are drawn, in percent, while the TV shows the video in HDR10, HDR10+, HLG or
    /// Dolby Vision. 100 changes nothing; SDR videos always keep their subtitles at full brightness
    /// (`AetherPlayer.applySubtitleBrightness`).
    var hdrSubtitleBrightness = 100.0
    /// The page's Live TV rewind (patches/web/0127), this device's own: how far back a live channel is kept
    /// from when it was tuned to, in minutes, to rewind and fast forward in; 0 keeps none. From the next
    /// channel tuned to (`AetherPlayer.options`).
    var liveRewindMinutes = 30.0
}

enum PlayerProtocol {
    static func isWebURL(_ value: String) -> Bool {
        guard let scheme = URL(string: value)?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    static func load(_ message: Message) throws -> LoadRequest {
        guard let url = message.text("url") else { throw ProtocolError("player-load takes a url") }
        guard isWebURL(url) else { throw ProtocolError("only http(s) urls play") }
        return LoadRequest(
            url: url,
            headers: try headers(message["headers"]),
            startMs: message.number("startMs") ?? 0,
            append: message.flag("append") == true,
            audioLanguages: try languages(message["audioLanguages"]),
            subtitleLanguages: try languages(message["subtitleLanguages"]),
            subtitleMode: message.text("subtitleMode").flatMap(SubtitleMode.init(rawValue:)) ?? .default,
            live: message.flag("live") == true,
            framed: message.flag("framed") == true,
            pageTrailer: message.flag("trailer") == true,
            trailerSpot: message.text("trailerSpot").map { String($0.prefix(120)) },
            durationMs: message.number("durationMs").flatMap { $0.isFinite && $0 > 0 ? $0 : nil },
            pageCatchUp: message.flag("catchUp") == true
        )
    }

    static func change(_ message: Message) throws -> Change {
        Change(
            paused: message.flag("paused"),
            volume: message.number("volume"),
            muted: message.flag("muted"),
            speed: message.number("speed"),
            audio: try pick(message, "audio"),
            subtitle: try pick(message, "subtitle"),
            subtitleDelayMs: message.number("subtitleDelayMs")
        )
    }

    static func style(_ message: Message) throws -> Style {
        guard let look = message.object("subtitles") else { throw ProtocolError("player-style takes subtitles") }
        func colour(_ name: String) throws -> String {
            guard let value = look.text(name), value.range(of: colourPattern, options: .regularExpression) != nil else {
                throw ProtocolError("\(name) is not a colour")
            }
            return value
        }
        let fit: Fit
        switch message.text("fit") {
        case "crop": fit = .crop
        case "stretch": fit = .stretch
        default: fit = .fit
        }
        return Style(
            fit: fit,
            subtitles: SubtitleLook(
                scale: look.number("scale") ?? 1,
                bold: look.flag("bold") == true,
                color: try colour("color"),
                outlineColor: try colour("outlineColor"),
                outlineSize: look.number("outlineSize") ?? 0,
                shadowSize: look.number("shadowSize") ?? 0,
                font: try look.text("font").flatMap(font),
                backColor: try colour("backColor"),
                box: look.flag("box") == true,
                forceStyle: look.text("override") == "force",
                position: look.number("position") ?? 100
            )
        )
    }

    static func settings(_ message: Message) -> PlayerSettings {
        var settings = PlayerSettings()
        settings.hardwareDecoding = message.flag("hardwareDecoding") != false
        settings.dolbyVision = message.flag("dolbyVision") != false
        settings.audioChannels = message.text("audioChannels") ?? "auto"
        settings.passthroughAuto = message.flag("passthroughAuto") == true
        if !settings.passthroughAuto {
            settings.passthrough = (message["passthrough"] as? [Any])?
                .compactMap { $0 as? String }
                .filter { passthroughFormats.contains($0) } ?? []
        }
        settings.audioDelayMs = message.number("audioDelayMs") ?? 0
        settings.dialogueBoost = max(0, message.number("dialogueBoost") ?? 0)
        settings.nightMode = message.flag("nightMode") == true
        settings.objectAudio = message.flag("objectAudio") == true
        settings.objectAudioLayout = message.text("objectAudioLayout") == "9.1.6" ? .l916 : .l714
        settings.upscaling = message.flag("upscaling") == true
        settings.upscalingAnime = message.flag("upscalingAnime") == true
        settings.dolbyVisionFel = message.flag("dolbyVisionFel") == true
        settings.dualLayerDolbyVision = message.flag("dualLayerDolbyVision") != false
        // Only the page's own choices; anything else is off.
        let toneMapNits = message.number("hdrToneMapNits") ?? 0
        settings.hdrToneMapNits = hdrToneMapPeaks.contains(toneMapNits) ? toneMapNits : 0
        settings.upscalingFullHD = message.flag("upscalingFullHD") == true
        settings.upscalingLive = message.flag("upscalingLive") == true
        // The page's choices run from 40 to 100 (20 was the app's own slider's floor): never so dim the text
        // can't be read.
        let brightness = message.number("hdrSubtitleBrightness") ?? 100
        settings.hdrSubtitleBrightness = brightness.isFinite ? min(100, max(20, brightness)) : 100
        // Only the page's own choices (`LIVE_REWIND_MINUTES`); anything else is its default half hour.
        let rewind = message.number("liveRewindMinutes") ?? 30
        settings.liveRewindMinutes = liveRewindChoices.contains(rewind) ? rewind : 30
        // The page still sends its Cache size (`cacheMb`); the player always buffers as Automatic.
        return settings
    }

    /// The page's font names, which are Android's. The overlay maps each to a family tvOS has (`SubtitleFonts`).
    private static func font(_ name: String) throws -> String? {
        guard SubtitleFonts.names.contains(name) else { throw ProtocolError("\(name) is not a font") }
        return name
    }

    private static let colourPattern = "^#([0-9a-fA-F]{6}|[0-9a-fA-F]{8})$"
    // Tags as written elsewhere: `pt-BR`, and `pt_BR`, which `AetherPlayer.sameLanguage` reads as the same.
    private static let languagePattern = "^[A-Za-z0-9_-]{1,16}$"
    private static let passthroughFormats: Set<String> = ["ac3", "eac3", "dts", "dts-hd", "truehd"]
    /// The peaks the page's HDR10 tone mapping offers (`HDR_TONE_MAPS` in patches/web/0072).
    private static let hdrToneMapPeaks: Set<Double> = [200, 300, 400, 600, 800, 1000, 1500, 2000]
    /// The minutes the page's Live TV rewind offers (`LIVE_REWIND_MINUTES` in patches/web/0127).
    private static let liveRewindChoices: Set<Double> = [0, 15, 30, 60, 120]
    private static let headerNameCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'*+-.^_`|~"
    )

    static func headers(_ value: Any?) throws -> [String: String] {
        guard let map = value as? Message else { return [:] }
        var headers: [String: String] = [:]
        for (name, raw) in map {
            guard let text = raw as? String,
                  !name.isEmpty,
                  name.unicodeScalars.allSatisfy(headerNameCharacters.contains),
                  text.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value <= 0x7e })
            else { throw ProtocolError("header \(name) is not allowed") }
            headers[name] = text
        }
        return headers
    }

    private static func languages(_ value: Any?) throws -> [String] {
        guard let list = value as? [Any] else { return [] }
        // A preference the player only weighs: one it can't read is left out, rather than the whole load
        // refused over a tag saved elsewhere in another form.
        return list.compactMap { item in
            guard let code = item as? String, code.range(of: languagePattern, options: .regularExpression) != nil else {
                NSLog("[player] left out a language preference it can't read: %@", String(describing: item))
                return nil
            }
            return code
        }
    }

    private static func pick(_ message: Message, _ name: String) throws -> Pick? {
        guard let value = message[name] else { return nil }
        if value is NSNull { return .off }
        guard let id = value as? String, !id.isEmpty, id.allSatisfy(\.isASCIIDigit) else {
            throw ProtocolError("\(name) \(value) is not a track")
        }
        return .track(id)
    }
}

extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
