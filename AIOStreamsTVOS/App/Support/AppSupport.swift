import AIOEngine
import os
import UIKit

/// Who the app is to the page and to Jellyfin servers.
enum Identity {
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"

    /// Kept by the app, since the page's storage may be cleared with the caches.
    static let deviceId: String = {
        let key = "aiostreams.deviceId"
        if let saved = UserDefaults.standard.string(forKey: key) { return saved }
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(id, forKey: key)
        return id
    }()

    static let device = UIDevice.current.name.isEmpty ? "Apple TV" : UIDevice.current.name

    /// The system's clock is 24-hour: the hour the region (and a 24-hour choice over it) writes has no
    /// AM/PM marker. Read as each page loads, for the page's Time format on Automatic (`hours24`).
    static var hours24: Bool {
        let format = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .current) ?? ""
        return !format.contains("a")
    }

    /// Ends in "iPad" so the web app offers the iOS players (Infuse, VLC) for external playback.
    static var userAgent: String {
        let os = UIDevice.current.systemVersion.replacingOccurrences(of: ".", with: "_")
        return "Mozilla/5.0 (iPad; CPU OS \(os) like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) AIOStreamsTV/\(version)"
    }
}

/// The app's folders. tvOS keeps only caches on disk, which it may clear when space runs low.
enum AppFolders {
    static let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    static let subtitles = caches.appendingPathComponent("subtitles", isDirectory: true)

    static func create() {
        try? FileManager.default.createDirectory(at: subtitles, withIntermediateDirectories: true)
        // mpv's folders, from before the app played with AetherEngine.
        for old in ["mpv", "shaders"] {
            try? FileManager.default.removeItem(at: caches.appendingPathComponent(old, isDirectory: true))
        }
    }
}

/**
 * What the page's mpv.conf editor shows. The page offers it while its engine
 * setting says mpv, but this app plays with AetherEngine, which has no
 * config file, so saving changes nothing.
 */
enum MPVConfig {
    static let text = """
    # This app plays with AetherEngine, not mpv, so options here do nothing.
    # Sound and subtitle settings are under Settings → Playback.

    """
}

/**
 * When the page's web process ended and what memory looked like then, to see
 * whether it runs out while browsing or while a video plays. The web process
 * is WebKit's own; its size comes from WebKit (`AIOWebView.webProcessMB`),
 * sampled every few seconds, as it's gone by the time it has ended.
 */
@MainActor
enum MemoryLog {
    private(set) static var lines: [String] = []
    private(set) static var pageEnds = 0

    /// The page's web process in MB, or nil where WebKit doesn't say.
    static var webMB: () -> Int? = { nil }
    /// WebKit's graphics process in MB, which holds the page's decoded pictures and layers; nil where WebKit doesn't say.
    static var gpuMB: () -> Int? = { nil }
    /// How the last `webMB` and `gpuMB` got their figures, or why they got none.
    static var routes: () -> (page: String?, gpu: String?) = { (nil, nil) }
    private static var loggedRoutes: String?
    private static var lastWebMB: Int?
    private static var peakWebMB: Int?
    private static var lastGpuMB: Int?
    private static var peakGpuMB: Int?
    private static var sampler: Timer?

    /// Samples the web process from now on, for its size before it ends and its largest.
    static func startSampling() {
        guard sampler == nil else { return }
        sampler = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            MainActor.assumeIsolated { sample() }
        }
    }

    private static func sample() {
        if let mb = webMB() {
            lastWebMB = mb
            peakWebMB = max(peakWebMB ?? 0, mb)
        }
        if let mb = gpuMB() {
            lastGpuMB = mb
            peakGpuMB = max(peakGpuMB ?? 0, mb)
        }
        // Logged when it changes, not every 5 s.
        let text = routeText
        if text != loggedRoutes {
            loggedRoutes = text
            NSLog("[memory] %@", text)
        }
    }

    private static var routeText: String {
        let (page, gpu) = routes()
        return "Page memory from: \(page ?? "not asked yet"); WebKit graphics memory from: \(gpu ?? "not asked yet")"
    }

    /// This app's own memory, as tvOS counts it against the app's limit.
    static var appMB: Int? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? Int(info.phys_footprint >> 20) : nil
    }

    /// What the app may still take before tvOS ends it.
    static var leftMB: Int { Int(os_proc_available_memory() >> 20) }

    static var now: String {
        let page = webMB().map { "page \($0) MB, " } ?? ""
        let gpu = gpuMB().map { "WebKit graphics \($0) MB, " } ?? ""
        return page + gpu + "app \(appMB.map { "\($0) MB" } ?? "?"), \(leftMB) MB left"
    }

    /// What ended the page's web process, from WebKit's reason (`AIOPageEnd`).
    static func cause(_ reason: AIOPageEnd) -> String {
        switch reason.rawValue {
        case 0: return "out of memory"
        case 1: return "too much processor time"
        case 2: return "closed by WebKit"
        // tvOS killing it for memory comes through as this too, as WebKit only sees its process die.
        case 3: return "crashed or ran out of memory"
        case 4: return "WebKit's graphics process crashing repeatedly"
        default: return "no reason given"
        }
    }

    /// When WebKit last said the page's process stopped answering, while it still hasn't.
    private static var unresponsiveSince: Date?

    /// The page's own count of what it holds, from its last `tvos-page-stats`, and the largest picture total seen.
    private static var lastStats: String?
    private static var lastStatsAt: Date?
    /// The page's size and WebKit's own drawing scale, before the bridge reports 1 to the page.
    private static var pageScale: String?

    /// How sharply the screen draws: whether artwork past 1920 wide could show at all.
    private static var screenText: String {
        let screen = UIScreen.main
        let size = screen.nativeBounds.size
        var text = "Screen: \(Int(size.width))x\(Int(size.height)) pixels, scale \(String(format: "%g", screen.scale)) (native \(String(format: "%g", screen.nativeScale)))"
        if let page = pageScale { text += "; \(page)" }
        return text
    }
    private static var peakPictureMB: Int?

    /// The page's last few moves from page to page, newest last, so an end can be put next to one.
    private static var moves: [(at: Date, from: String, to: String)] = []

    /// Full collections of the page's garbage the app asked WebKit for, or nil where it can't ask.
    private static var collections: Int? = 0
    private static var lastCollection: Date?

    /// The app asked WebKit to collect the page's garbage; `done` is false where WebKit has no way.
    static func pageGarbageCollected(_ done: Bool) {
        guard done else {
            collections = nil
            return
        }
        collections = (collections ?? 0) + 1
        lastCollection = Date()
    }

    private static var collectionText: String {
        guard let collections else { return "the page's garbage can't be collected on demand by this WebKit" }
        let last = lastCollection.map { ", last \(seconds($0)) ago" } ?? ""
        return "the page's garbage collected on demand \(collections) times\(last)"
    }

    /// A `tvos-page-moved` message: the page went from one path to another, such as Back to `/`.
    static func pageMoved(from: String, to: String) {
        moves.append((Date(), from, to))
        if moves.count > 4 { moves.removeFirst(moves.count - 4) }
    }

    /// A `tvos-page-stats` message: the pictures, canvases and elements the page holds, every 5 s.
    static func pageStats(_ message: Message) {
        func int(_ name: String) -> Int { Int(message.number(name) ?? 0) }
        let pictureMB = int("pictureMB")
        peakPictureMB = max(peakPictureMB ?? 0, pictureMB)
        var text = "pictures \(pictureMB) MB in \(int("pictures"))"
        text += " (artwork \(int("artworkMB")) MB in \(int("artwork")), \(int("released")) released"
        if let largest = message.text("largest"), !largest.isEmpty {
            text += ", largest \(largest)"
            if let from = message.text("largestFrom"), !from.isEmpty { text += " (\(from))" }
        }
        text += ")"
        if int("canvases") > 0 { text += ", canvases \(int("canvasMB")) MB in \(int("canvases"))" }
        if int("videos") > 0 { text += ", \(int("videos")) videos" }
        // Loaded but no longer on the page: let go of yet still held, or not yet collected.
        if int("offPage") > 0 {
            text += ", \(int("offPageLoaded")) pictures off the page still loaded (\(int("offPageMB")) MB"
            text += ", \(int("offPage")) off the page in all, \(int("imagesMade")) made since load"
            // Which closed pages are still held, and with what: a leak keeps one of each.
            if let by = message.text("offPageBy"), !by.isEmpty {
                text += "; from \(int("offPageRoutes")) pages, \(by)"
            }
            // Still carrying React's own properties: React never finished unmounting them.
            text += "; \(int("offPageReact")) still tied to React"
            text += "; \(int("pagesDismantled")) closed pages taken apart)"
        }
        // What may hold closed pages: what the page left listening, and its intervals.
        if let listeners = message.text("listenersBy") {
            text += ", listeners \(listeners), \(int("intervals")) intervals"
            text += ", \(int("appListeners")) listening to the app"
        }
        // Animations, which WebKit's timeline holds with their element after they end.
        if let animations = message.text("animationsBy") { text += ", animations \(animations)" }
        // What the page keeps from the server (patches/web/0064), counted by its items.
        if message.number("queries") != nil {
            text += ", server data \(int("queryItems")) items in \(int("queries")) queries"
            text += " (\(int("queryPages")) catalog pages"
            if let key = message.text("queryLargest"), !key.isEmpty {
                text += ", largest \(key) with \(int("queryLargestItems")) items"
            }
            text += ")"
        }
        text += ", \(int("cards")) cards, \(int("elements")) elements"
        if let most = message.text("mostUi"), !most.isEmpty { text += " (most \(most))" }
        if let path = message.text("path"), !path.isEmpty { text += " on \(path)" }
        if int("episodes") > 0 { text += ", \(int("episodes")) episodes" }
        if int("layers") > 0 { text += ", \(int("layers")) glide layers" }
        if int("layerCount") > 0 {
            text += ", drawing layers about \(int("layerMB")) MB in \(int("layerCount")) near the screen (\(int("blurCount")) blurred)"
        }
        if message.flag("artWash") == true { text += ", artwork background shown" }
        if let marks = message.text("appArt"), !marks.isEmpty { text += " (page marks: \(marks))" }
        if message.flag("cardPreview") == true { text += ", a card preview open" }
        // The artwork workers decode inside the page's process, outside the picture counts above.
        if int("artWorkers") > 0 {
            text += ", artwork workers \(int("artWorkers")): \(int("artRunning")) running"
            text += " (\(int("artSlow")) slow, most \(int("artPeak"))), \(int("artQueued")) queued"
            text += ", \(int("artKeptMB")) MB kept in \(int("artKept"))"
        } else {
            text += ", no artwork workers"
        }
        // Pictures the app fitted to the width the page asked for (ImageFit), since launch, and why any weren't.
        let fits = ImageFit.current
        if fits.drawn + fits.passed + fits.failed > 0 {
            text += ", pictures through the app \(fits.drawn) drawn down, \(fits.passed) as sent, \(fits.failed) failed"
            if !fits.lastError.isEmpty { text += " (last: \(fits.lastError))" }
        }
        lastStats = text
        lastStatsAt = Date()
        if let viewport = message.text("viewport") {
            pageScale = "the page is \(viewport) at a drawing scale of \(message.number("drawScale").map { String(format: "%g", $0) } ?? "?")"
        }
    }

    /// WebKit's word that the page's process stopped answering it, or answers again.
    static func pageResponsive(_ responsive: Bool, playing: Bool) {
        let doing = playing ? "with a video loaded" : "while browsing"
        if !responsive {
            guard unresponsiveSince == nil else { return }
            unresponsiveSince = Date()
            note("page stopped responding \(doing)")
        } else if let since = unresponsiveSince {
            unresponsiveSince = nil
            note("page responding again after \(seconds(since)) \(doing)")
        }
    }

    private static func seconds(_ since: Date) -> String {
        String(format: "%.1f s", Date().timeIntervalSince(since))
    }

    /// `path` is where the page was, such as `/discover`, so the log names the page that ended.
    static func pageEnded(playing: Bool, reason: AIOPageEnd, at path: String?) {
        pageEnds += 1
        // Whether it was hung as it ended tells a hang from a crash or a memory kill.
        var before = unresponsiveSince.map { "; not responding for \(seconds($0)) before" }
            ?? "; responding up to the end"
        unresponsiveSince = nil
        var sizes = lastWebMB.map { "page \($0) MB" } ?? ""
        if let gpu = lastGpuMB { sizes += (sizes.isEmpty ? "" : ", ") + "WebKit graphics \(gpu) MB" }
        if !sizes.isEmpty { before += "; \(sizes) at most 5 s before" }
        if let stats = lastStats {
            let ago = lastStatsAt.map { "\(seconds($0)) before" } ?? "at most 5 s before"
            before += "; the page held \(stats) \(ago)"
        }
        // Whether it ended as it moved between pages, such as Back to Home, and the moves before that.
        if let last = moves.last {
            before += "; \(seconds(last.at)) after going from \(last.from) to \(last.to)"
            let earlier = moves.dropLast().reversed().map { "\($0.from) to \($0.to) \(seconds($0.at)) before" }
            if !earlier.isEmpty { before += " (earlier: \(earlier.joined(separator: ", ")))" }
        }
        lastWebMB = nil
        lastGpuMB = nil
        lastStats = nil
        lastStatsAt = nil
        moves = []
        before += "; \(collectionText)"
        let page = path.map { " on \($0)" } ?? ""
        note("page's web process ended (\(cause(reason)))\(page) \(playing ? "with a video loaded" : "while browsing")\(before)")
    }

    static func warning(playing: Bool) {
        note("memory warning \(playing ? "with a video loaded" : "while browsing")")
    }

    private static func note(_ what: String) {
        let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        let line = "\(time): \(what); \(now)"
        NSLog("[memory] %@", line)
        lines.append(line)
        if lines.count > 6 { lines.removeFirst(lines.count - 6) }
    }

    /// For the app menu and the diagnostics.
    static var report: [String] {
        var peak = peakWebMB.map { ", the page at most \($0) MB" } ?? ""
        if let gpu = peakGpuMB { peak += ", WebKit graphics at most \(gpu) MB" }
        if let pictures = peakPictureMB { peak += ", the page's pictures at most \(pictures) MB" }
        var head = ["Memory: \(now); the page reloaded \(pageEnds) times since launch\(peak)", screenText, routeText, collectionText]
        if let stats = lastStats { head.append("The page now holds \(stats)") }
        return head + lines
    }
}

/// Answers to the page's requests about the app itself.
@MainActor
enum AppAnswers {
    static func appInfo() -> Message {
        [
            "type": "app-info",
            // About shows it as the "tvOS app" (patches/web/0010).
            "app": Identity.version,
            "platform": "android",
            "mpv": NSNull(),
            "ffmpeg": "FFmpeg in AetherEngine \(AetherPlayer.version)",
            "player": "AetherEngine \(AetherPlayer.version)",
            // The torrent and usenet engine's release (Engine/), as the other apps send it.
            "engine": EngineHost.version,
            "ac3Encoder": false,
        ]
    }

    /// How the video and its sound play, what the TV does with them, and the engine's latest audio lines.
    static func videoLines(player: AetherPlayer?, window: UIWindow?) -> [String] {
        let matching = window.map { $0.avDisplayManager.isDisplayCriteriaMatchingEnabled ? "on" : "off" } ?? "unknown"
        var lines = player?.report ?? ["Player: not started"]
        lines.append("Match Content: \(matching)")
        let stalls = EngineLogBook.recentStalls
        if !stalls.isEmpty {
            lines.append("")
            lines.append("Last \(stalls.count) stalls across videos, newest last:")
            lines += stalls
        }
        let streams = EngineLogBook.recentStreams
        if !streams.isEmpty {
            lines.append("")
            lines.append("Torrent and usenet engine log, newest last:")
            lines += streams
        }
        let player = EngineLogBook.recentPlayer
        if !player.isEmpty {
            lines.append("")
            lines.append("Player log, newest last:")
            lines += player
        }
        let audio = EngineLogBook.recentAudio
        if !audio.isEmpty {
            lines.append("")
            lines.append("Engine's audio and loading log, newest last:")
            lines += audio
        }
        let upscaling = EngineLogBook.recentUpscaling
        if !upscaling.isEmpty {
            lines.append("")
            lines.append("Upscaling log, newest last:")
            lines += upscaling
        }
        let subtitles = EngineLogBook.recentSubtitles
        if !subtitles.isEmpty {
            lines.append("")
            lines.append("Subtitle log, newest last:")
            lines += subtitles
        }
        // Trailers that start by themselves: the page's reasons (patches/web/0162), YouTube's lookups, the player's loads.
        let trailers = EngineLogBook.recentTrailers
        lines.append("")
        if trailers.isEmpty {
            lines.append("Trailer log: nothing yet since the app started")
        } else {
            lines.append("Trailer log, newest last:")
            lines += trailers
        }
        let cards = EngineLogBook.recentCardTrailers
        if !cards.isEmpty {
            lines.append("")
            lines.append("Card trailer log, newest last:")
            lines += cards
        }
        return lines
    }

    static func diagnostics(player: AetherPlayer?, window: UIWindow?, web: String?, server: String?) -> Message {
        var lines = [
            "AIOStreams for Apple TV \(Identity.version)",
            "tvOS \(UIDevice.current.systemVersion), \(UIDevice.current.model)",
        ]
        lines += videoLines(player: player, window: window)
        lines.append("")
        lines += MemoryLog.report
        lines.append("")
        lines += TopShelf.report
        lines.append("")
        lines += [
            "Web app: \(web ?? "unknown")",
            "Server: \(server ?? "none")",
        ]
        return ["type": "diagnostics", "text": lines.joined(separator: "\n")]
    }

    /// What the app ships besides the page, for the page's Licences list. FFmpegBuild bundles dav1d, zimg
    /// and libzvbi (its README's licence table; libzvbi's GPL files are left out of that build), the
    /// engine's `TrueHDObjectAudio` trait links LibTrueHD with truehdd's crates (Apache-2.0), and
    /// swift-libass bundles libass with FreeType, FriBidi, HarfBuzz, fontconfig and libpng (its README's
    /// prebuilt versions).
    static let licenses: Message = [
        "type": "licenses",
        "texts": [
            "GNU Lesser General Public License, version 3, with AetherEngine's Apple Store exception: https://github.com/superuser404notfound/AetherEngine/blob/main/LICENSE",
            "GNU Lesser General Public License, version 2.1: https://www.gnu.org/licenses/old-licenses/lgpl-2.1.html",
            "MIT License: https://opensource.org/license/mit",
            "BSD 2-Clause License: https://opensource.org/license/bsd-2-clause",
            "WTFPL: https://www.wtfpl.net/about/",
            "GNU Library General Public License, version 2: https://www.gnu.org/licenses/old-licenses/lgpl-2.0.html",
            "ISC License: https://opensource.org/license/isc-license-txt",
            "FreeType License (or GPL-2.0): https://gitlab.freedesktop.org/freetype/freetype/-/blob/master/docs/FTL.TXT",
            "PNG Reference Library License, version 2: https://github.com/pnggroup/libpng/blob/libpng16/LICENSE",
            "Fontconfig licence (MIT style): https://gitlab.freedesktop.org/fontconfig/fontconfig/-/blob/main/COPYING",
            "Apache License, version 2.0: https://www.apache.org/licenses/LICENSE-2.0 (LibTrueHD's NOTICE: https://github.com/superuser404notfound/LibTrueHD/blob/main/NOTICE)",
            "GNU Affero General Public License, version 3: https://www.gnu.org/licenses/agpl-3.0.html",
            // The engine's crates.io crates also use these (`licenceTexts`). (AIOStreamsTVOS)
            "Apache License, version 2.0: https://www.apache.org/licenses/LICENSE-2.0",
            "Zero-Clause BSD License: https://opensource.org/license/0bsd",
            "The Unlicense: https://unlicense.org",
            "BSD 3-Clause License: https://opensource.org/license/bsd-3-clause",
            "BSD 1-Clause License: https://opensource.org/license/bsd-1-clause",
            "zlib License: https://opensource.org/license/zlib",
            "Unicode License v3: https://www.unicode.org/license.txt",
            "Community Data License Agreement, Permissive, version 2.0: https://cdla.dev/permissive-2-0/",
        ],
        "libraries": ([
            ["name": "AetherEngine", "licence": "LGPL-3.0", "url": "https://github.com/superuser404notfound/AetherEngine", "texts": [0]],
            // Its yenc and gf16 crates are MIT; the crates.io crates it builds in follow, each its own (`engineCrates`).
            ["name": "AIOStreams engine", "version": EngineHost.version, "licence": "AGPL-3.0-only", "url": "https://github.com/AIOStreams/engine", "texts": [11, 2]],
            ["name": "FFmpeg (FFmpegBuild)", "licence": "LGPL-2.1-or-later", "url": "https://github.com/superuser404notfound/FFmpegBuild", "texts": [1]],
            ["name": "dav1d (FFmpegBuild)", "licence": "BSD-2-Clause", "url": "https://code.videolan.org/videolan/dav1d", "texts": [3]],
            ["name": "zimg (FFmpegBuild)", "licence": "WTFPL", "url": "https://github.com/sekrit-twc/zimg", "texts": [4]],
            ["name": "libzvbi (FFmpegBuild)", "licence": "LGPL-2.0-or-later", "url": "https://github.com/zapping-vbi/zvbi", "texts": [5, 2]],
            ["name": "libdovi (LibDovi)", "licence": "MIT", "url": "https://github.com/quietvoid/dovi_tool", "texts": [2]],
            ["name": "LibTrueHD", "licence": "MIT", "url": "https://github.com/superuser404notfound/LibTrueHD", "texts": [2]],
            ["name": "truehd and oamd (truehdd, in LibTrueHD)", "licence": "Apache-2.0", "url": "https://github.com/truehdd/truehdd", "texts": [10]],
            ["name": "swift-libass", "licence": "MIT", "url": "https://github.com/mihai8804858/swift-libass", "texts": [2]],
            ["name": "libass", "version": "0.17.3", "licence": "ISC", "url": "https://github.com/libass/libass", "texts": [6]],
            ["name": "FreeType", "version": "2.13.2", "licence": "FTL OR GPL-2.0-or-later", "url": "https://freetype.org", "texts": [7]],
            ["name": "FriBidi", "version": "1.0.14", "licence": "LGPL-2.1-or-later", "url": "https://github.com/fribidi/fribidi", "texts": [1]],
            ["name": "HarfBuzz", "version": "8.5.0", "licence": "MIT", "url": "https://github.com/harfbuzz/harfbuzz", "texts": [2]],
            ["name": "fontconfig", "version": "2.15.0", "url": "https://www.freedesktop.org/wiki/Software/fontconfig/", "texts": [9]],
            ["name": "libpng", "version": "1.6.43", "licence": "libpng-2.0", "url": "http://www.libpng.org/pub/png/libpng.html", "texts": [8]],
        ] as [Message]) + engineCrates.map { crate -> Message in
            ["name": crate.name, "version": crate.version, "licence": crate.licence, "url": crate.url,
             "texts": AppAnswers.texts(of: crate.licence)]
        },
    ]

    /// Each SPDX licence the engine's crates name, by its text's place in `licenses`' texts.
    private static let licenceTexts: [String: Int] = [
        "LGPL-2.1": 1, "LGPL-2.1-or-later": 1, "MIT": 2, "BSD-2-Clause": 3, "WTFPL": 4, "ISC": 6,
        "AGPL-3.0-only": 11, "AGPL-3.0": 11, "Apache-2.0": 12, "0BSD": 13, "Unlicense": 14,
        "BSD-3-Clause": 15, "BSD-1-Clause": 16, "Zlib": 17, "Unicode-3.0": 18, "CDLA-Permissive-2.0": 19,
    ]

    /// The texts of each licence an SPDX expression names, as "MIT OR Apache-2.0", in its order and once each.
    private static func texts(of expression: String) -> [Int] {
        var found: [Int] = []
        for id in expression.components(separatedBy: CharacterSet(charactersIn: " ()/")) {
            if let text = licenceTexts[id], !found.contains(text) { found.append(text) }
        }
        return found
    }

    /// This app doesn't update itself; it's built and installed from Xcode.
    static let updateState: Message = [
        "type": "update-state", "state": "off", "channel": NSNull(), "version": NSNull(), "error": NSNull(),
    ]
}

/// Back to the TV's home screen, as the Menu button does. tvOS has no public call for it.
func suspendApp() {
    UIControl().sendAction(#selector(URLSessionTask.suspend), to: UIApplication.shared, for: nil)
}
