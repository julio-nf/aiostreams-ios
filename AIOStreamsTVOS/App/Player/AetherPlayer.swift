import AetherHost
import AVFoundation
import Combine
import UIKit

/// What the player reports, always on the main thread, in the page's `player-*` terms.
@MainActor
protocol PlayerListener: AnyObject {
    /// Only the fields that changed, in the page's `player-state` terms.
    func playerState(_ state: Message)
    func playerTracks(_ tracks: [Message])
    func playerChapters(_ chapters: [Message])
    /// `start`, `loaded` or `restart`, as mpv's events.
    func playerEvent(_ name: String)
    func playerEnded(reason: String, error: String?, cause: String?, status: Int?)
}

/**
 * AetherEngine playing the page's videos. FFmpeg reads the file, and
 * VideoToolbox and AVPlayer play it, so tvOS does what it does for its own
 * apps: Match Content's HDR10, HLG and Dolby Vision modes, and Dolby Atmos.
 *
 * Atmos, which is what this is set up around:
 * - E-AC-3 with Atmos (JOC), the streaming services' Atmos, is copied into
 *   the stream AVPlayer plays untouched, and tvOS sends it to the receiver as
 *   Dolby MAT. That needs the HDMI route at full width, so the audio session
 *   is activated per video (`AudioOutput`).
 * - TrueHD and DTS-HD can't be bitstreamed by an Apple TV, so they're decoded
 *   to multichannel PCM, up to 7.1, as Infuse does. TrueHD Atmos and DTS:X
 *   play as their 7.1, without objects or heights, unless the page's Object
 *   audio switch is on: then the engine renders them into a 7.1.4 or 9.1.6
 *   bed, the page's Speakers choice.
 * - Anything that shapes the sound (stereo, 5.1) decodes it, which drops the
 *   objects; so does a TV whose ARC takes only stereo.
 *
 * The rest follows what mpv reported, so `PlayerChannel` and the page are unchanged.
 */
@MainActor
final class AetherPlayer {
    let engine: AetherEngine
    private let view: AetherPlayerView
    private let subtitles: SubtitleOverlay
    weak var listener: PlayerListener?

    private var watching = Set<AnyCancellable>()
    private var loading: Task<Void, Never>?
    private var generation = 0
    /// The pause and play of `settleAudio` is under way, so the page isn't told about it.
    /// How many of the app's own pauses and plays are under way, hidden from the page: `settleAudio`'s and
    /// `nudgeFrozenLiveStart`'s. A count, as the two can overlap and one's end mustn't end the other's.
    private var reopeningCount = 0
    private var reopening: Bool { reopeningCount > 0 }
    private func endReopening() { reopeningCount = max(0, reopeningCount - 1) }
    /**
     * The video has loaded paused and waits for the HDMI link to widen under the Dolby primer before
     * it plays (`holdForLink`), so its sound is set up on the wide link: the page sees buffering, as
     * during the load, rather than a paused video.
     */
    private var holdingForLink = false

    /// The file loaded or loading, and the one to play after it.
    private(set) var current: LoadRequest?
    private var queued: LoadRequest?
    /// Its end has been reported, so the state the engine reports after it is the next file's.
    private var ended = true

    private var settings = PlayerSettings()
    private var paused = false
    private var volume = 1.0
    private var muted = false
    private var speed = 1.0
    private var leftWithFile = false
    private var lastBuffered: Double?
    /// The file's buffer, stalls, dropped frames and rates, for the report.
    private var health = PlaybackHealth()
    /// The source connection the file opened with, which a change in the menu leaves as it is.
    private var openedHeld = false
    /// The file is loading, or playing, again as live after AVPlayer gave up on it (`failed`), so it isn't again.
    private var reloadedAsLive = false
    /**
     * The file is loading, or playing, again read straight through from its start (`LoadOptions.sequentialOrigin`),
     * as its origin answered a byte range with other bytes (`failed`), so it isn't again. IPTV catch-up archives
     * do: the page showed "Playback failed: source origin answers byte ranges with other bytes" (AE#958).
     */
    private var reloadedSequentially = false
    /**
     * Catch-up read straight through from an Xtream archive (`Timeshift`), which seeks by asking for the
     * programme again from a later minute: the minutes into it the address now playing starts at. Every
     * position and length the page hears is moved by them, so its seek bar runs over the whole programme.
     */
    private var timeshiftMinutes = 0
    private var timeshiftOffset: Double { Double(timeshiftMinutes) * 60 }
    /// Where in a catch-up programme the address now playing starts, in seconds, for the seek bar's pictures
    /// (`Thumbnails`), which the engine's own seconds run from. 0 for anything else.
    var catchUpOffsetSeconds: Double { timeshiftOffset }
    /// Changes before each load replaces the engine's session, for an in-flight catch-up still (`Thumbnails`).
    var thumbnailGeneration: Int { generation }
    /// A catch-up session has loaded and still owns its cache, so a still can be asked of it (`Thumbnails`).
    var catchUpThumbnailsReady: Bool {
        guard current.map({ Timeshift($0.url) != nil }) == true else { return false }
        return loadedAt != nil && !ended
    }
    /// Where in that address the seek that asked for it lands, once the read holds it (`land(within:)`).
    private var landWithin: Double?
    /// A seek the engine was asked for on such a source, which a refusal asks the archive again for (`seekEvent`).
    private var timeshiftSeek: Double?
    /**
     * A catch-up whose read broke off, asked for again (`failed`). A straight read can't pick up at a byte,
     * so the engine leaves the recovery to the app (its sequential-origin read error). Cleared by a new
     * programme and by the page's seeks.
     */
    private enum CatchUpFailure: Equatable { case noAnswer, status, refused }

    private struct CatchUpRecovery {
        /// Where in the programme the last retry asked to play from.
        var seconds: Double
        /// Where in the programme the stream broke: how far the read had got, ahead of the playhead by up to
        /// the forward window. A retry that breaks there again is the archive's damage, which is skipped past.
        var breakAt: Double
        /// Minutes skipped in a row, past stretches of the archive that broke again where they had.
        var skips: Int
        /// Tries in a row at `seconds` that showed no picture.
        var tries: Int
        /// Retries that broke again at `breakAt`: one is still taken for the network, as a retry refills its
        /// read to about where the last one stopped whether or not the archive is damaged there.
        var repeats = 0
        /// The last failure's kind, so each kind's try limit counts only consecutive failures of that kind.
        var failure: CatchUpFailure = .noAnswer
    }
    /// Tries at one place the panel answered with an error status before the minute is skipped.
    private static let catchUpStatusTries = 2
    /// Tries at one place the panel refused (401, 403, a metered 429) before the failure goes to the page: a
    /// panel at its connection limit refuses while it still counts the connection that just broke.
    private static let catchUpRefusedTries = 3
    private var catchUpRecovery: CatchUpRecovery?
    /// A retry waiting before it asks the archive again (`catchUpBackoff`), which a seek, a load or a stop drops.
    private var recoveryWait: Task<Void, Never>?
    /// The catch-up playing showed a picture, so a failure is its stream breaking off, not an archive that isn't there.
    private var catchUpPlayed = false
    /// Minutes skipped before the failure goes to the page.
    private static let catchUpSkips = 4
    /// Opens tried at one place with no answer from the panel before the failure goes to the page: about 30 s
    /// of waits between them.
    private static let catchUpTries = 5
    /// A break no further on than this from the last one is the same stretch breaking again.
    private static let catchUpProgressSeconds: Double = 5
    /// The wait before try `n` at one place: 1 s before the first, so a panel can let go of the connection that
    /// broke, then 2, 4, 8 and 16 s.
    private static func catchUpBackoff(_ tries: Int) -> TimeInterval {
        tries <= 1 ? 1 : min(16, pow(2, Double(tries - 1)))
    }
    /// A retry that came due while the app was in the background, made as it comes back (`becameActive`).
    private var retryOnReturn: (request: LoadRequest, seconds: Double)?
    /**
     * The load under way picks up the same video at another place: a catch-up asked for again from another
     * minute of its archive, for a seek outside what its read holds or after its stream broke off. The page
     * sees the video go on, not a new one: no `start` or `loaded`, and its picks, added subtitles, skips and
     * the health report stay, the picks and subtitles put back on the new load (`restorePicks`).
     */
    private var reopenedLoad = false
    /// The page has heard `loaded` for this video, so a reopened load doesn't send it again.
    private var pageHeardLoaded = false
    /**
     * A reopened load waits paused, the page seeing buffering, until it has landed where it was asked to
     * (`land(within:)`), rather than playing the minute's start before it, its position jumping back and
     * on again. Held with `holdingForLink`, which `endLandingHold` hands on to.
     */
    private var landingHold = false
    /// The reopened load hasn't put the page's picks back yet (`restorePicks`): the engine's own reports of
    /// its tracks and picks, which start empty with the load, don't reach the page meanwhile.
    private var restoringPicks = false
    /**
     * The archive sent media for the reopened load (its read grew, or it had a picture ready, held or not),
     * so a failure after it is the archive's stream breaking again rather than no answer. Not "the viewer saw
     * a picture": held to land, the read can break at a damaged spot before the hold ends.
     */
    private var mediaSinceReopen = false
    /**
     * `settleAudio` has run for this load's first picture. The engine clears its first-picture flag whenever
     * it rebuilds the session (an upscaling change, a return from the background, an audio track switch), and
     * each rebuild would queue another hidden pause and play a few seconds later. Those that need one ask for it
     * themselves (`becameActive`, `change`); `start` clears this for a new load.
     */
    private var settledAudioThisLoad = false
    /// How far into the programme this load's read got, the playhead or the buffer, whichever is further:
    /// kept as it goes (`noteReached`), as the engine's clock may be reset by the time a failure is reported.
    private var attemptReached: Double = 0

    /// The video playing is a catch-up from an Xtream archive read straight through, which the engine can't
    /// reload partway or switch the audio of: the app asks its archive again from a minute instead.
    private var catchUpReadsStraight: Bool {
        guard let request = current, !ended, !engine.isLive, Timeshift(request.url) != nil else { return false }
        return engine.isSequentialOrigin || reloadedSequentially
    }

    /// Brings `attemptReached` up to what the engine's clock says now, once this load has loaded (before,
    /// the clock may still be the last load's).
    private func noteReached() {
        guard current != nil, loadedAt != nil, engine.state != .loading else { return }
        let reached = timeshiftOffset + max(engine.clock.currentTime, engine.clock.bufferedPosition)
        if reached.isFinite { attemptReached = max(attemptReached, reached) }
    }
    /// The page's own audio pick, put back after a reopened load by its stream index (`audioSourceStreamIndex`).
    private var pageAudio: (id: Int, language: String?)?
    /// The page's subtitle pick in its own ids (`pageSubtitleID`), an added subtitle's or none included.
    private var pageSubtitle: Pick?
    /**
     * Subtitles the page added, in order, as the server or the user's file named them: added again after a
     * reopened load, as the engine forgets them with each. `pageID` is the id the page knows the track by,
     * which stays; `engineID` is the engine's for it now, which a reopened load can change, the engine
     * numbering them afresh with each load and the page having replaced one between. Both meet at the edges:
     * the tracks and picks the page is sent, and the picks and replacements it sends.
     */
    private var addedTracks: [(pageID: Int, engineID: Int, track: ExternalSubtitleTrack, pageURL: String?)] = []
    /// The id the next added subtitle is known to the page by: the engine's own, until a reopened load.
    private var nextAddedPageID = AetherEngine.externalSubtitleTrackIDBase
    /// The page's `player-subtitle-lines` ask, asked again after a reopened load.
    private var linesAsked: (id: String, onLines: ([Message]) -> Void)?
    /// The lines already sent for it, so a reopened load sends only new ones, and whether the file's index's
    /// lines were among them: a reopen can cancel the watch while it still waits on the index.
    private var linesKept: (id: String, lines: SentLines, indexSent: Bool)?
    /// The watch under way has sent the file's index's lines (`watchLines`).
    private var indexLinesSent = false
    /// The last position the page was told, in its measure, which a reload read straight through resumes from.
    private var shownSeconds: Double = 0
    /// A live channel's rewind window, in whole seconds, as the page was last told (`liveRangeChanged`).
    private var lastLiveRange: (start: Int, end: Int)?
    /**
     * A live channel's window and length while it plays in a box of the page (`boxed`), as Live TV's preview
     * is: they move every second, and each move drew the page's player again, which stuttered the guide's
     * scroll beside it. Only the seek bar on the whole screen shows them, so a box holds them here and
     * `framed` sends them as the video goes onto the whole screen. Whether there is a window at all still
     * goes at once. (AIOStreamsTVOS)
     */
    private var heldWhileBoxed: Message = [:]
    /// The page has the file's length (`durationMs`), so a boxed live channel's later ones can wait.
    private var durationSent = false
    /// Asked for a live channel's rewind history: more than any Apple TV holds, so only the engine's quarter
    /// of the free space bounds it; 1 TiB rather than Int.max, so nothing the engine adds to it can overflow.
    private static let liveRewindByteBudget = 1 << 40
    /**
     * A window shorter than this isn't offered to the page. A second, so the seek bar is there as soon as
     * the channel is: it waited for 15 s of history before, which hid the rewind for the first seconds of
     * every channel, and a press back then lands on what there is, as the engine keeps a seek inside it.
     */
    private static let liveRangeLeast = 1
    /// The live channel playing was loaded with a rewind window (the page's Live TV rewind wasn't Off).
    /// Off, no window goes to the page, not even the playlist's own that AVPlayer reads a channel with.
    private var rewindsLive = false
    /**
     * The live channel is loading, or playing, again on AVPlayer (`LoadOptions.nativeRemoteHLS`) because the
     * engine's live-ingest reader identified none of its audio (`loaded`), so it isn't again. Seen on an IPTV
     * channel with two AC-3 tracks: "Could not find codec parameters ... unspecified sample rate" with the
     * full 60 s probe, then "error decoding the audio block", and a silent picture, where other players had
     * sound. AVPlayer reads the playlist itself and decodes AC-3; a picture it can't show (HEVC in MPEG-TS)
     * goes back to the ingest reader by the engine's own fallback (`nativeRemoteHLSIngestFallback`).
     */
    private var liveOnAVPlayer = false

    /**
     * The page picked a subtitle (or none) for the file that plays, so the app's own pick doesn't
     * replace it. A trailer on AVPlayer (`LoadRequest.playsOnAVPlayer`) lists its tracks only once
     * AVPlayer has read them, often after the load returned, and AVPlayer may pick one itself by the
     * system's caption settings: the app's pick runs again then (`repickLateSubtitles`), unless the
     * page has picked since.
     */
    private var subtitlePickedByPage = false
    /// The subtitle tracks and the active one when the app last picked, so it picks again only on a change.
    private var lastPickedOver: (tracks: Int, active: Int?)?
    /**
     * The video plays in a box of the page (`player-frame`), as a trailer playing by itself in the hero,
     * a card or a title page does, rather than on the whole screen. Such a trailer opened into the
     * trailer player goes on playing, only on the whole screen: the same load, so its subtitles are
     * picked again as it moves (`framed`).
     */
    private var boxed = false
    /// What the page picked for the trailer on the whole screen, put back when it comes back there.
    private var fullScreenPick: Pick?

    /// Where the page's skips end, in ms (`setSkips`).
    private var skipEnds: [Double] = []

    /// A URL for the log: its host and the end of its path, without the query, where tokens go.
    static func shortened(_ url: URL) -> String {
        let path = url.path.split(separator: "/").suffix(2).joined(separator: "/")
        return "\(url.host ?? "?")/…/\(path)"
    }

    /**
     * One connection to the source, read as playback needs it, instead of
     * ranged requests that end when the read-ahead fills and open again as it
     * drains (`LoadOptions.heldSourceConnection`). HTTP/1.1 only. On by
     * default: ranged requests start again at least every 128 MB, every
     * dozen seconds of a remux, each waiting for the source's first byte, and
     * more often once the buffer is full and the read-ahead drains. Set from
     * the app menu, where a choice made before stays; a file opens with the
     * setting it finds, so it applies from the next video.
     */
    static var heldSourceConnection: Bool {
        get { UserDefaults.standard.object(forKey: "player.heldSourceConnection") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "player.heldSourceConnection") }
    }

    init(view: AetherPlayerView, subtitles: SubtitleOverlay) throws {
        EngineLogBook.install()
        engine = try AetherEngine()
        self.view = view
        self.subtitles = subtitles
        // The page's controls are the transport, so the app owns Now Playing (`NowPlaying`).
        engine.ownsVideoNowPlayingSession = true
        engine.ownsSoftwareNowPlaying = true
        // The app plays no other sound, so the session goes when playback does; otherwise a
        // receiver can keep repeating the last Atmos frame after the player is gone.
        engine.deactivatesAudioSessionOnStop = true
        // A video paused on the way to the Home screen (the app pauses it as it goes to the background) keeps its session
        // through the background, so coming back doesn't open it again (`becameActive`). It doesn't play in the
        // background. Where tvOS took the decoder all the same, the engine says so (`needsForegroundVideoRestore`)
        // and the video is opened again as before.
        engine.retainsVideoPipelineWhenBackgrounded = true
        engine.bind(view: view)
        subtitles.videoRect = { [weak self] in self?.videoRect() ?? .zero }
        subtitles.videoSize = { [weak self] in
            guard let engine = self?.engine else { return .zero }
            return CGSize(width: Double(engine.sourceVideoWidth), height: Double(engine.sourceVideoHeight))
        }
        watch()
        let lifecycle = NotificationCenter.default
        observers = [
            lifecycle.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.enteredBackground() }
            },
            lifecycle.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.becameActive() }
            },
        ]
    }

    private var observers: [NSObjectProtocol] = []

    static var version: String { AetherEngine.version }

    // MARK: Requests

    func load(_ request: LoadRequest) {
        // mpv's `append`: after the file playing, which the page only asks of a player in its own window.
        if request.append, current != nil, !ended {
            queued = request
            warm(request)
            return
        }
        start(request)
    }

    private func warm(_ request: LoadRequest) {
        guard !request.live, !request.isTrailer else { return }
        warmNext(request.url, headers: request.headers)
    }

    /**
     * The next video's first bytes (and the index at its end, where the file keeps it), fetched while
     * the current one plays, so its load starts from them rather than asking for them. The engine adopts
     * them only for this exact address and these headers; one it declines costs nothing but the fetch.
     * The page names the next episode once the countdown to it comes up (`player-warm`, patches/web/0035),
     * and loads it itself when the episode ends; nil, or a new one, drops the warm under way.
     */
    func warmNext(_ address: String?, headers: [String: String]) {
        warming?.cancel()
        warming = nil
        guard let address, PlayerProtocol.isWebURL(address), let url = URL(string: address),
              !LoadRequest.isTrailerHost(url) else { return }
        let name = Self.shortened(url)
        warming = Task.detached(priority: .utility) {
            let report = await AetherEngine.prewarm(url: url, httpHeaders: headers)
            guard !Task.isCancelled else { return }
            EngineLogBook.note("[player] warmed the next video \(name): \(report)")
        }
    }

    /// The warm of the next video, replaced when another is named.
    private var warming: Task<Void, Never>?

    /// `asLive`: loaded again as live after AVPlayer gave up on it as a finished video (`failed`).
    /// `onAVPlayer`: a live channel loaded again on AVPlayer, its audio unidentified on the engine's reader (`loaded`).
    /// `sequential`: loaded again read straight through, its origin fabricating byte ranges (`failed`).
    /// `at`: such a catch-up from an Xtream archive, from that many seconds into the programme: its address
    /// from the minute they fall in, landing on them once the read holds them (`seek`, `failed`).
    /// `reopen`: the same video going on from there, as the page sees it (`reopenedLoad`).
    private func start(_ request: LoadRequest, asLive: Bool = false, onAVPlayer: Bool = false, sequential: Bool = false,
                       at seconds: Double? = nil, reopen: Bool = false) {
        recoveryWait?.cancel()
        recoveryWait = nil
        retryOnReturn = nil
        // A pick still settling was the last video's: a new one's tracks are numbered afresh, and a
        // reopened load puts the page's pick back itself (`restorePicks`).
        cancelSubtitlePicks()
        let shift = seconds.flatMap { at in Timeshift(request.url).map { (archive: $0, minute: Int(at / 60)) } }
        guard let url = URL(string: shift.map { $0.archive.address(from: $0.minute) } ?? request.url) else { return }
        // Each retry keeps the other's mark, so the two can't take turns on the same file.
        reloadedAsLive = asLive || (sequential && reloadedAsLive)
        liveOnAVPlayer = onAVPlayer
        reloadedSequentially = sequential || (asLive && reloadedSequentially)
        // As `Timeshift.address(from:)` keeps it: at least the programme's last minute.
        timeshiftMinutes = shift.map { min($0.minute, $0.archive.minutes - 1) } ?? 0
        timeshiftSeek = nil
        // A load from the page starts its recovery afresh; a seek's or a retry's comes with a position.
        if seconds == nil { catchUpRecovery = nil }
        if current?.url != request.url { catchUpPlayed = false }
        landWithin = shift != nil ? seconds.map { $0 - timeshiftOffset }.flatMap { $0 > 1 ? $0 : nil } : nil
        shownSeconds = shift != nil ? (seconds ?? 0) : request.startMs / 1000
        if let shift {
            EngineLogBook.note("[player] catch-up: its archive asked for from minute \(timeshiftMinutes) of \(shift.archive.minutes)")
        }
        if current != nil, !ended {
            keepLastVideo(ending: onAVPlayer ? "loaded again on AVPlayer for its sound"
                : asLive ? "loaded again as live"
                : shift != nil ? "loaded again from a later minute of its archive, for a seek"
                : "another video took its place")
            // The same channel goes on, or the same programme for a seek: the page isn't told it stopped.
            if !onAVPlayer && shift == nil { listener?.playerEnded(reason: "stop", error: nil, cause: nil, status: nil) }
        }
        // The page's seek bar runs over this channel's window, which goes with it.
        if lastLiveRange != nil {
            lastLiveRange = nil
            listener?.playerState(["liveRange": NSNull()])
        }
        heldWhileBoxed = [:]
        durationSent = false
        // The page names the new video once it starts (`now-playing`).
        if !asLive && !onAVPlayer && !sequential { title = nil }
        flushStartTiming()
        generation += 1
        let generation = generation
        loadBegan = ProcessInfo.processInfo.systemUptime
        readBegan = loadBegan
        watchRouteDuringStart()
        audioReadyAt = nil
        loadedAt = nil
        current = request
        queued = nil
        ended = false
        reopenedLoad = reopen
        restoringPicks = reopen
        settledAudioThisLoad = false
        mediaSinceReopen = false
        attemptReached = 0
        if !reopen {
            addedTracks = []
            nextAddedPageID = AetherEngine.externalSubtitleTrackIDBase
            subtitlePickedByPage = false
            pageAudio = nil
            pageSubtitle = nil
            pageHeardLoaded = false
            // The page sends the next file's skips once it has loaded it.
            skipEnds = []
            health = PlaybackHealth()
            linesAsked = nil
        }
        lastPickedOver = nil
        boxed = request.framed
        fullScreenPick = nil
        lastBuffered = nil
        // The page asks again for the next file's reference track; a reopened load asks for it itself
        // (`restorePicks`), as the engine's second subtitle channel goes with the load, and sends only the
        // lines the page hasn't had.
        if reopen, let asked = linesAsked, watchedTrack != nil {
            // A resumed watch started from what was kept, so what it has sent covers it.
            let before = linesKept?.id == asked.id ? linesKept : nil
            linesKept = (asked.id, sentLines, indexLinesSent || before?.indexSent == true)
        } else if !reopen {
            linesKept = nil
        }
        endLineWatch()
        subtitles.reset()
        // Full brightness until the new file's first picture says what the TV shows it in.
        subtitles.brightness = 1
        if reopen {
            listener?.playerState(["idle": false, "buffering": true, "positionMs": shownSeconds * 1000])
        } else {
            listener?.playerEvent("start")
            // A new file starts with no subtitle, and the page is told so. The engine let go of the last file's
            // with `stop()` already gone, which reports nothing, and a file that picks none never changes it
            // again: the page kept the last channel's track as the one showing, its menu ticked it with nothing
            // on screen, and it never sent a pick it took as made. A pick for this file follows from the engine.
            listener?.playerState(["idle": false, "buffering": true, "positionMs": shownSeconds * 1000, "subtitle": NSNull()])
        }
        // With the primer, the video loads paused and starts once the link is wide (`holdForLink`); a reopened
        // load that lands partway into its minute, also until it has landed (`landingHold`).
        landingHold = reopen && landWithin != nil
        holdingForLink = primes || landingHold
        // The engine keeps the picture-in-picture subtitle delay from one load to the next, and the page's
        // delay arrives before the load it belongs to: so each load sets it for its own kind, the page's
        // delay for a file and none for an Xtream catch-up, whose panel mustn't be read ahead on.
        engine.setSoftwareSubtitleDelay(Timeshift(request.url) == nil ? subtitleDelaySeconds : 0)
        loading?.cancel()
        // A live stream has to be declared to the engine; it plays from the live edge. A Live TV channel
        // comes declared by the page, which spares it `LiveHLS`'s requests (the master playlist, then its
        // first variant, each on a connection of its own, before the engine asks for them again) and plays
        // a raw MPEG-TS channel, which isn't a playlist, as live too. Anything else that could be a playlist
        // is asked, alongside the audio session's activation rather than after it.
        let declaredLive = asLive || onAVPlayer || request.live
        let checks = !declaredLive && !request.isTrailer && LiveHLS.mayBePlaylist(url)
        let waitsForSession = primes
        loading = Task { [weak self] in
            async let checked: LiveHLS.Verdict? = checks ? LiveHLS.check(url, headers: request.headers) : nil
            // The session's activation is a round trip to the system's audio server, and it went in front
            // of the whole load. It runs beside the load now, which opens the file for far longer; AVPlayer
            // activates the session itself as it plays (engine #24), so nothing in the load needs it
            // first. The Dolby primer plays into the session, so with the primer on the load still waits.
            let activation = Task { @MainActor [weak self] in
                await withCheckedContinuation { done in AudioOutput.activate { done.resume() } }
                guard let self, generation == self.generation else { return }
                self.audioReadyAt = ProcessInfo.processInfo.systemUptime
            }
            if waitsForSession { await activation.value }
            guard let self, generation == self.generation else { return }
            // Silent Dolby through the load, until the video's sound has started, so decoded
            // multichannel sound isn't downmixed into a stereo link (Continuous Audio Connection off).
            // A trailer goes without: it's a couple of minutes long and nearly always stereo.
            if request.isTrailer {
                AudioOutput.stopPrimer(after: 0)
            } else {
                AudioOutput.startPrimer()
            }
            var live = declaredLive
            if let verdict = await checked {
                guard generation == self.generation else { return }
                live = verdict.live
                // The load waited for it, so its time is the start's too.
                self.markStart("live check done")
                EngineLogBook.note("[player] live check: \(verdict.reason) (\(Self.shortened(url)))")
            } else if request.live, !asLive {
                EngineLogBook.note("[player] live: the page says so (\(Self.shortened(url)))")
            }
            guard generation == self.generation else { return }
            if asLive { EngineLogBook.note("[player] loading again as live (\(Self.shortened(url)))") }
            if onAVPlayer { EngineLogBook.note("[player] loading the live channel again on AVPlayer (\(Self.shortened(url)))") }
            do {
                try await self.engine.load(
                    url: url,
                    // A straight read can't start partway, so it plays from the start.
                    startPosition: !live && !sequential && request.startMs > 0 ? request.startMs / 1000 : nil,
                    options: self.options(for: request, live: live, sequential: sequential),
                    // A reopened load takes the page's audio pick by its stream index, the same programme's
                    // streams coming in the same order; the engine falls back to its own pick if it isn't there.
                    audioSourceStreamIndex: reopen ? self.pageAudio.map { Int32($0.id) } : nil
                )
                guard generation == self.generation else { return }
                self.loadedAt = ProcessInfo.processInfo.systemUptime
                self.loaded(request)
            } catch is CancellationError {
                // Another load took its place.
            } catch {
                guard generation == self.generation else { return }
                self.failed(error.localizedDescription)
            }
        }
    }

    /// How the file plays: mostly the page's sound settings, read for Atmos (see the type's notes).
    private func options(for request: LoadRequest, live: Bool, sequential: Bool = false) -> LoadOptions {
        var options = LoadOptions()
        options.httpHeaders = request.headers
        // An origin that answers byte ranges with other bytes, read from byte 0 on one request, with the length
        // the server gives, as the engine can't read it from the file's end (AE#958).
        if sequential && !live {
            options.sequentialOrigin = true
            options.declaredDurationSeconds = request.durationMs.map { $0 / 1000 }
        }
        // The engine takes a live playlist onto its own HLS reader, which puts the headers on every playlist
        // and segment request: a `.m3u8` at once, any other address once it answers with a playlist (AE#363).
        // Without this it plays the playlist in AVPlayer as a finished one.
        options.isLive = live
        // Loaded again for its sound (`liveOnAVPlayer`): AVPlayer reads the live playlist itself.
        if live && liveOnAVPlayer { options.nativeRemoteHLS = true }
        // As much of a live channel as the page's Live TV rewind asks for (patches/web/0127, a half hour by
        // default), from when it was tuned in, kept to rewind and fast forward in (`liveRangeChanged`); Off
        // keeps none, and the page shows no seek bar. Bounded by the disk alone: the engine keeps its live
        // history within a quarter of the free space, and an explicit budget lifts the 2 GiB it would also
        // cap it at, which an hour of an HD channel passes (about 3.6 GB at 8 Mbit/s). A channel with a high
        // bitrate, or a fuller Apple TV, keeps less than it asks for, and the window shows what it holds.
        // On AVPlayer's own reading of a playlist the playlist's window is what there is.
        rewindsLive = live && settings.liveRewindMinutes > 0
        if rewindsLive {
            options.dvrWindowSeconds = settings.liveRewindMinutes * 60
            // The loopback route's history is the session's disk budget; the software player's, its ring's.
            options.sessionCacheByteBudget = Self.liveRewindByteBudget
            options.liveDVRByteBudget = Self.liveRewindByteBudget
        }
        // A trailer AVPlayer can open plays on AVPlayer from its own address, as another player would:
        // remuxed by the engine, a trailer's closed captions (CEA-608 in the video, or a caption track)
        // never reached AVPlayer, as the engine's playlist declares none, and the stream showed no track.
        // The engine's subtitle styling and audio conversion don't matter for a trailer, and AVPlayer
        // draws the captions itself (`pickSubtitle` turns them on or off).
        if request.playsOnAVPlayer { options.nativeRemoteHLS = true }
        // The open's probe budget stays the engine's (60 s of the stream). A 5 s cap on live opens left an
        // IPTV channel's AC-3 tracks unidentified ("Could not find codec parameters ... unspecified sample
        // rate"): the session played the picture with no sound, which other players had (Nov 2026).
        // Held for the link, it plays from `releaseHold` instead.
        options.autoplay = !paused && !holdingForLink
        options.preferredAudioLanguages = request.audioLanguages
        // A reopened load takes the track the page picked by its stream index (`start`), and by its language
        // where the index isn't there: the engine doesn't switch audio after the load on a straight read.
        if reopenedLoad, let language = pageAudio?.language, !language.isEmpty {
            options.preferredAudioLanguages = [language] + request.audioLanguages
        }
        // Matching tracks are normally confirmed as Atmos in the background, for the track names and the
        // statistics. A catch-up doesn't: the pass opens another handle, which a one-connection panel may
        // refuse or use to break playback.
        // The engine would skip the pass on a held source connection (the default here), which it reads
        // as an origin that refuses a second request. This app holds it for throughput, and debrid and
        // Jellyfin sources take a second request, so the pass runs on its own handle either way.
        options.confirmAtmos = Timeshift(request.url) == nil
        options.confirmsAtmosOnHeldSourceConnection = Timeshift(request.url) == nil
        if let manager = view.window?.avDisplayManager {
            options.matchContentEnabled = manager.isDisplayCriteriaMatchingEnabled
        }
        // A video drawn in a box of the page (a trailer playing by itself, `LoadRequest.framed`): the TV stays in
        // the mode it's in rather than blanking to match a muted preview. The engine writes no criteria and
        // waits for none (AE#842's `.host`); the same session shown whole afterwards keeps that mode too.
        if request.framed { options.displayCriteriaOwner = .host }
        if request.isTrailer {
            // Not only YouTube's: a server's own trailer files and other sites' links come here too.
            let host = URL(string: request.url)?.host ?? "no host"
            let place = request.framed ? "in a box" : "on the whole screen"
            let route = request.playsOnAVPlayer ? "on AVPlayer from its own address" : "through the engine"
            let spot = request.trailerSpot.map { " (\($0))" } ?? ""
            EngineLogBook.note("[trailer] player\(spot): loading from \(host), \(place), \(route)")
        }
        // TrueHD, DTS and DTS-HD can't leave an Apple TV as a bitstream, so they're decoded and reach
        // the receiver as multichannel PCM, up to 7.1, as Infuse plays them: TrueHD Atmos and DTS:X
        // as their 7.1, without the objects and heights, unless the page's Object audio switch is on
        // (below). A TV's plain ARC takes only stereo PCM, so a soundbar behind one gets stereo;
        // `.surroundCompat` would give it Dolby Digital Plus 5.1 instead, lossy, with 7.1 folded into
        // 5.1, which is why it isn't used. E-AC-3 and AC-3 are copied on the AVPlayer route either way.
        options.audioBridgeMode = .lossless
        // The page's Object audio switch, off by default: the engine renders TrueHD Atmos objects and
        // DTS:X heights into the page's Speakers layout, 7.1.4 (the default) or 9.1.6, the two DTS:X
        // renders into. tvOS sends it to the receiver as 12 or 16 channels of PCM inside Dolby MAT, so
        // the receiver shows Atmos, and fits it to the speakers it has. Only on
        // tvOS 26 and later, at 48 kHz, and with Audio channels on Automatic (below); the rest keeps the
        // 7.1 above. Dialogue boost and night mode keep it: since engine 7.82 they shape the rendered bed
        // itself (`BedShaper`), heights included, where they had folded it to 7.1 first. With it on, the engine's automatic audio pick also
        // prefers a TrueHD Atmos or DTS:X track over another format in the same language. On the
        // engine's software player (AV1, VP9, interlaced H.264, Hardware decoding off) an E-AC-3 Atmos
        // track used to go to tvOS's renderer compressed, which played nothing (de850fa); since engine
        // 7.59 (AE#995) tvOS's own Atmos decoder renders it into the speaker bed, as TrueHD Atmos is.
        // Only with the page's Audio channels on Automatic, the one setting the page shows the switch
        // under: 7.1 is a limit too, and plays their 7.1; Stereo and 5.1 shape the sound, which the
        // engine would put ahead of the render anyway.
        if settings.objectAudio && settings.audioChannels == "auto" {
            options.objectAudioRendering = .render(settings.objectAudioLayout)
        }
        options.audioShaping = shaping
        options.audioDelaySeconds = settings.audioDelayMs / 1000
        // The page's Anime upscaling for anime, and its Upscale other video (patches/web/0033) for the rest:
        // the engine's automatic route for SDR video below 1080p, which then plays on its software player.
        // Since engine 7.82 (AE#1229) that is VideoToolbox super resolution then Lanczos-3 for SD (Lanczos-3
        // alone where the device has no super resolution, an A12 Apple TV), and Lanczos-3 alone above SD, as
        // 720p measured far better with it; no MetalFX. Not the official app's anime shaders, and only on tvOS
        // 26 and later; HDR, Dolby Vision, a source as large as the display and AirPlay keep their route, and
        // the engine logs one `[Upscale]` line why. A trailer plays as it is: it's short, mostly full size, and a muted
        // preview in a card. A live channel goes by the page's Upscale live channels instead (below).
        // The page's Upscale live channels (patches/web/0107), off by default: a live channel gets both stages, this
        // one and Lanczos-3 at 1080p (1080i included, deinterlaced on that player first), whatever the other
        // switches say. It plays on the engine's software player then, with the software live DVR for rewinding,
        // and on an SD channel the first seconds after tuning in pass through while the super resolution model
        // loads (about 4 s cold). Not a channel played on AVPlayer itself (`liveOnAVPlayer`), which no stage reaches, nor one
        // with its audio in a stream of its own, which the engine leaves on its route. Read at each load, so a
        // change takes effect from the next channel tuned to (`applyUpscaling` is VOD only).
        // A catch-up, a programme from a channel's archive, is a channel's picture too, so it goes by Upscale
        // live channels, not Upscale other video, Upscale 1080p video or Anime upscaling: it loads as a finished
        // file, not live, which had given it those (`LoadRequest.isCatchUp`). It has no live DVR to rewind in,
        // and AVPlayer never reads it itself (`liveOnAVPlayer` is a live channel's).
        let channel = live || request.isCatchUp
        let upscalesLive = channel && !(live && liveOnAVPlayer) && settings.upscalingLive
        options.upscalesLowResolutionVideo = (channel ? upscalesLive : settings.upscaling) && !request.isTrailer
        // Anime plays through the engine's line-art scaler (Anime4K mode A, small, since engine 7.63): it
        // also takes 1080p and 10-bit SDR, which the automatic route can't. Anything else keeps the
        // automatic route. It is for drawn content only, so it follows the page's anime test; a live
        // channel is never taken for anime.
        options.upscaleScaler = !channel && settings.upscalingAnime ? .lineArt : .automatic
        // The page's Upscale 1080p video (patches/web/0107), off by default: SDR 1080p (anything above 720p up to
        // 1920x1080, cropped rips included) to a 4K display with Lanczos-3, which the engine measured at VMAF 94.0
        // against 85.5 for the Apple TV's own bilinear scaling. It moves the video onto the engine's software
        // player, as the stage below 1080p does: E-AC-3 Atmos plays as its bed there and the app has no picture in
        // picture for that player, which is why it's a setting of its own, 1080p being most of a library. HDR, Dolby
        // Vision, a display no larger than the video and AirPlay keep their route. With the stage below 1080p on
        // too, the engine picks by size: an anime title keeps line art up to 1080p, the rest above 720p gets Lanczos.
        options.upscalesFullHDVideo = (channel ? upscalesLive : settings.upscalingFullHD) && !request.isTrailer
        loadedUpscaling = options.upscalesLowResolutionVideo
        loadedLineArt = !channel && settings.upscalingAnime
        loadedFullHD = options.upscalesFullHDVideo
        refusedUpscaling = nil
        if !settings.hardwareDecoding { options.preferredDecodePath = .software }
        // Dolby Vision plays as its HDR10 / HLG base layer, HDR10+ metadata included, on a TV without Dolby
        // Vision always and on a Dolby Vision TV when the page's Dolby Vision switch is off: no Profile 7 ->
        // 8.1 RPU conversion and no Dolby Vision in the container, so AVPlayer composes nothing per frame.
        // Profile 5 has no base layer and keeps Dolby Vision either way.
        if !settings.dolbyVision || !AetherEngine.displayCapabilities.supportsDolbyVision {
            options.dolbyVisionHandling = .baseLayerOnly
        }
        // The page's Dolby Vision profile 7 FEL switch (patches/web/0039), off by default and only with Dolby
        // Vision on. A profile 7 video with a full enhancement layer stays on the native route, converted to
        // single-layer 8.1 as always; with the switch on, the engine also folds the enhancement layer's luma
        // residual into the 8.1 RPU's luma curve per scene, so the TV's own Dolby Vision decoder applies most
        // of its effect (`DolbyVisionFelCurves`, AE#988). The fold is on by default in an engine built with
        // that trait, so the switch has to turn it off. It holds a GOP back between demuxer and segmenter,
        // so a start or a seek is slower than with it off (AE#1018 measured 0.5 to 4 s on an Apple TV 4K),
        // and the engine pauses it by itself where the TV can't use it (a display without Dolby Vision).
        // The audio stays AVPlayer's, so Atmos objects keep playing.
        // Profile 7 FEL handling (patches/web/0039 + 9001): mutually exclusive between full GPU dual-layer
        // composition (`DualLayerDolbyVision`) and single-layer curve fold (`DolbyVisionFelCurves`).
        let useDualLayer = AetherEngine.OptionalComponent.dualLayerDolbyVision.isBuiltIn
            && settings.dolbyVision
            && settings.dualLayerDolbyVision
            && !request.isTrailer
        options.foldsDolbyVisionFEL = settings.dolbyVision && settings.dolbyVisionFel && !useDualLayer
        if AetherEngine.OptionalComponent.dualLayerDolbyVision.isBuiltIn {
            options.preferDualLayerDolbyVision = useDualLayer
        }
        // The page's HDR10 tone mapping (patches/web/0072), off by default: an HDR10 video whose declared
        // peak is above the chosen one plays on the engine's software player, each frame tone mapped
        // (BT.2390) to that peak, and the TV is told it, so it doesn't tone map again (#957, engine 7.68).
        // That costs AVPlayer's picture-in-picture and plays E-AC-3 Atmos as its bed. Dolby Vision, HDR10+,
        // HLG, SDR, a title within the peak or without metadata keep their route, and the engine logs one
        // `[VideoProcessing]` line why. A trailer plays as it is: it's short, and a muted preview in a card.
        if settings.hdrToneMapNits > 0 && !request.isTrailer {
            options.videoProcessing = VideoProcessingOptions(targetPeakNits: settings.hdrToneMapNits)
        }
        // Always Automatic: the page's Cache size is hidden on tvOS (web patch 0030), and a size saved
        // before then is ignored.
        // Automatic buffers 10 minutes ahead, which a remux needs to ride out a slow stretch of the
        // source: about 6 GB at 80 Mbit/s. The engine's own automatic (~40 s ahead) is a few hundred
        // MB of a remux, gone in one hiccup. The bytes are left to the engine's quarter of the free
        // space, so a fuller Apple TV buffers less than 10 minutes rather than filling up. The
        // engine's software player keeps its packets in memory on tvOS, 96 MB ahead and 128 MB
        // behind, and neither changes anything there.
        // Live can't be read ahead of the broadcast, so it keeps the engine's own live window (nothing set).
        if !live {
            options.forwardBufferSegments = Self.automaticWindowSegments
            // A catch-up read straight through keeps a minute ahead instead: the engine reports a break as the
            // read fails, up to the window ahead of the playhead, and each reopen reads its minute again from
            // the start, so a short window keeps both the re-read and a skip past a damaged stretch small.
            // An IPTV archive is a few Mbit/s, so a minute still rides out an ordinary hiccup; a seek further
            // ahead than it asks the archive again (`seekEvent`).
            if sequential, Timeshift(request.url) != nil { options.forwardBufferSegments = Self.catchUpWindowSegments }
            // Without a budget, a window of 150 or fewer keeps the engine's 2 GiB cap, under 4 minutes
            // of a remux. Asking for more than any Apple TV holds leaves only the quarter-of-free-space
            // cap; 1 TiB rather than Int.max, so nothing the engine adds to it can overflow.
            options.sessionCacheByteBudget = 1 << 40
        }
        options.heldSourceConnection = Self.heldSourceConnection
        // Each VOD segment is served while it is still being written, so playback starts on its first
        // fragments instead of after the whole segment. The engine measured the first frame at 0.9 s
        // against 2.2 s over a 6 Mbit/s origin, with fewer early rebuffers. It is off by default in the
        // engine, and ignored for live, `nativeRemoteHLS` and the software player.
        options.progressiveSegmentDelivery = !live
        // A video stopped (back to its page) keeps its segments on disk, and a Resume of the same file plays
        // from them, fetching only what's missing (AE#1095): the engine measured the clock moving 0.7 s after
        // the reopen against 3.7 s. One kept video per process, in the disk budget it had while playing. Only
        // the same address with the same options takes it, so a link made afresh for each play, or a pause
        // before leaving (`autoplay`), loads as before; and any other load deletes it, a trailer previewing
        // on the page included. The engine ignores it for live, a straight read and the software player. Not
        // for a trailer, which nobody resumes. Nor for a torrent or usenet stream, whose engine keeps what
        // played on disk itself (Keep on disk, `EngineStreams`), past the app's next launch: a copy here
        // would hold the same video twice.
        options.retainsSessionCacheAfterStop = !live && !request.isTrailer
            && !EngineStreams.shared.serves(request.url)
        openedHeld = options.heldSourceConnection
        // ASS and SSA cues come as their event lines, for libass (`SubtitleOverlay`); other formats are unaffected.
        options.preserveASSMarkup = true
        // A text subtitle rendition AVPlayer can show itself, for the picture-in-picture window, where the
        // app's overlay can't go. Selected only while the window shows (`setPictureInPicture`).
        options.prepareNativeSubtitles = true
        // A picture that stops moving on AVPlayer while the clock runs on (SDR, the engine's own segments): the
        // engine repairs it at the position it's at, a bounded number of times, re-armed only by healthy
        // pictures. Not in picture in picture, while paused, seeking or buffering, nor on AirPlay; it needs
        // `pictureInPictureActive` set from the window's start to its end or failure (`setPictureInPicture`).
        options.nativeVideoFrameRecovery = true
        return options
    }

    /// Automatic's forward window: 10 minutes of the engine's 4 s segments.
    private static let automaticWindowSegments = 150
    /// A catch-up read straight through: a minute ahead.
    private static let catchUpWindowSegments = 15

    /// The page's channel limit, dialogue boost and night mode. Shaping needs the decoded sound, so any of them
    /// costs passthrough, and Atmos unless Object audio renders it: since engine 7.82 dialogue boost and night
    /// mode shape that bed with its heights. 7.1 and Automatic with no boost and night mode off shape nothing.
    private var shaping: AudioShaping {
        let maxChannels: Int?
        switch settings.audioChannels {
        case "stereo": maxChannels = 2
        case "5.1": maxChannels = 6
        default: maxChannels = nil
        }
        return AudioShaping(
            maxChannels: maxChannels,
            dialogueGainDB: settings.dialogueBoost,
            compressor: settings.nightMode ? .night : nil
        )
    }

    private func loaded(_ request: LoadRequest) {
        // A live channel whose audio the engine's live-ingest reader identified none of plays silent there
        // (`liveOnAVPlayer`): once more on AVPlayer, before the page hears it loaded.
        let audio = engine.audioTracks
        if engine.isLive, !liveOnAVPlayer, engine.videoRoute != .remoteBypass,
           !audio.isEmpty, audio.allSatisfy({ $0.channels <= 0 }) {
            let codecs = Set(audio.map(\.codec)).sorted().joined(separator: ", ")
            EngineLogBook.note("[player] live audio unidentified on the engine's reader (\(audio.count) tracks, \(codecs), 0 channels)")
            start(request, onAVPlayer: true)
            return
        }
        // Whether a channel that starts frozen was loaded paused by the app or stopped on its own.
        if engine.isLive {
            EngineLogBook.note("[player] live channel loaded on \(liveOnAVPlayer ? "AVPlayer" : "\(engine.videoRoute)"), "
                + "\(paused ? "paused, as the page last asked" : "playing"), engine \(engine.state)")
        }
        if paused { engine.pause() }
        if speed != 1 { engine.setRate(Float(speed)) }
        applyVolume()
        // The fonts the file carries for its ASS subtitles, before a track is picked; libass needs them for the
        // signs and typesetting. Those read at open are here now, so a track picked during the load starts
        // over; any the engine reads later come through `$fontAttachments` (`watch`).
        subtitles.setFonts(engine.fontAttachments)
        if reopenedLoad { restorePicks(request) } else { pickSubtitle(request) }
        reportTracks()
        reportChapters()
        applySkipLandings()
        if engine.duration > 0 { listener?.playerState(["durationMs": shownDurationMs(engine.duration)]) }
        if !reopenedLoad || !pageHeardLoaded {
            pageHeardLoaded = true
            listener?.playerEvent("loaded")
        }
        if let within = landWithin {
            landWithin = nil
            land(within: within)
        }
        // Held to land, the hold goes on once it has (`endLandingHold`).
        if holdingForLink && !landingHold { holdForLink() }
        if engine.isLive { nudgeFrozenLiveStart() }
        // Settings that arrived while the load ran, after it had read them.
        applyUpscaling()
    }

    /**
     * A live channel can start frozen on its first picture and play, with sound, after a pause and play.
     * The app does that pause and play itself, once, `frozenStartWait` after the load, unless the page
     * has paused it: on AVPlayer (`liveOnAVPlayer`) always, as its clock may move while the picture holds;
     * on the engine's own reader when the clock hasn't moved. A channel there froze too (Nov 9 report:
     * software decode, joined at a keyframe, its clock armed at the join and still there, 0.0 Mbps from
     * the source since), so the nudge isn't AVPlayer's alone. The engine's `play()` also takes a live
     * playhead behind the window to it, which a pause and play by hand did.
     *
     * The first try (7fda951) went to the live edge and played, and only when the clock had moved under
     * half a second: it didn't unfreeze the channel. Likely reasons, from the engine's code: on AVPlayer's
     * own playlist reading the edge seek returns early when the engine has no live window, `play()` on an
     * AVPlayer already at rate 1 changes nothing, and the clock may move while the picture holds. A
     * pause and play is what the viewer does, and the log lines keep how far the clock moved.
     */
    private func nudgeFrozenLiveStart() {
        let generation = generation
        let startedAt = engine.clock.currentTime
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.frozenStartWait * 1_000_000_000))
            guard let self, generation == self.generation, self.current != nil, !self.ended,
                  !self.paused, !self.holdingForLink, !self.reopening else { return }
            let moved = self.engine.clock.currentTime - startedAt
            let route = self.liveOnAVPlayer ? "AVPlayer" : "\(self.engine.videoRoute)"
            // The engine's own reader moves its clock only as it plays, so a moving one is playing.
            guard self.liveOnAVPlayer || moved < Self.frozenMoveSeconds else { return }
            EngineLogBook.note(String(format: "[player] the live channel on %@ moved %.1f s in %.0f s (%@, %@); pausing and playing it once",
                                      route, moved, Self.frozenStartWait, "\(self.engine.state)",
                                      self.engine.isBuffering ? "buffering" : "not buffering"))
            // Hidden from the page, as `settleAudio`'s pause and play is.
            self.reopeningCount += 1
            self.engine.pause()
            try? await Task.sleep(nanoseconds: UInt64(Self.frozenPauseSeconds * 1_000_000_000))
            guard generation == self.generation, self.current != nil, !self.ended else {
                self.endReopening()
                return
            }
            // Paused from the page meanwhile: it stays paused, and the page already knows.
            if !self.paused { self.engine.play() }
            // The play's own state change arrives after this call.
            DispatchQueue.main.async { self.endReopening() }
            guard !self.paused else { return }
            let resumedAt = self.engine.clock.currentTime
            try? await Task.sleep(nanoseconds: UInt64(Self.frozenStartWait * 1_000_000_000))
            guard generation == self.generation, self.current != nil, !self.ended else { return }
            EngineLogBook.note(String(format: "[player] after the pause and play, the live channel moved %.1f s in %.0f s",
                                      self.engine.clock.currentTime - resumedAt, Self.frozenStartWait))
        }
    }

    /// How long a live channel plays after its load before the app pauses and plays it.
    private static let frozenStartWait: TimeInterval = 3
    /// The pause between, about a viewer's press and press again.
    private static let frozenPauseSeconds: TimeInterval = 0.5
    /// Less than this in `frozenStartWait`, on the engine's own reader, and the channel hasn't started.
    private static let frozenMoveSeconds: TimeInterval = 0.5

    /**
     * How long the start is held for the soundbar to take the Dolby and widen the link, and how often
     * the session is looked at meanwhile. The session has read 2 channels on a wide link too (the
     * README's measurements), so the hold is usually all of this: an early start is for a route that
     * does report its width. On trial, like the pause and play after it.
     */
    private static let holdLongest: TimeInterval = 3
    private static let holdLook: TimeInterval = 0.25

    /// Sound the Apple TV decodes into more than 2 channels of PCM, which a stereo link downmixes.
    private var decodedChannels: Int? {
        guard let audio = activeAudio else { return nil }
        let decoded = engine.audioDelivery == .decoded
            || (engine.audioDelivery == .bridged && engine.loadedAudioIsLossless)
        var sent = audio.channels
        if let limit = shaping.maxChannels { sent = min(sent, limit) }
        return decoded && sent > 2 ? sent : nil
    }

    /**
     * The video has loaded paused, the Dolby primer playing since before the load. Sound the Apple TV
     * decodes into more than 2 channels waits `holdLongest`, the page still showing buffering, for the
     * soundbar to take the Dolby and widen the link (sooner if the session's output says it has more
     * than 2 channels); then the video plays while the Dolby still does, so its sound is set up on the
     * wide link rather than at the stereo it found. Everything else plays at once. The pause and play
     * after the Dolby (`settleAudio`) stays as the fallback until the soundbar shows it isn't needed.
     */
    private func holdForLink() {
        guard let sent = decodedChannels, AudioOutput.routeIsHDMI, AudioOutput.primerPlaying else {
            return releaseHold(note: nil)
        }
        let generation = generation
        let began = ProcessInfo.processInfo.systemUptime
        func look() {
            guard generation == self.generation, holdingForLink, current != nil, !ended else { return }
            let waited = ProcessInfo.processInfo.systemUptime - began
            let inUse = AudioOutput.channelsInUse
            let held = String(format: "%.1f", waited)
            if inUse > 2 {
                releaseHold(note: "held the start \(held) s, until the link had \(inUse) ch (\(sent) ch track)")
            } else if waited >= Self.holdLongest {
                releaseHold(note: "held the start \(held) s under the Dolby; the session read \(inUse) ch of "
                    + "\(AudioOutput.channelsAvailable) (\(sent) ch track)")
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdLook) { look() }
            }
        }
        look()
    }

    /// The video is playing, not paused, buffering, loading or seeking, which is when the overlay's display
    /// link runs its time on between the engine's clock readings (`SubtitleOverlay.setPlaying`).
    private var subtitlesPlaying = false

    /// The page's subtitle delay in seconds, as it last sent it, for the engine's picture-in-picture
    /// subtitles (`applyRest`, `start`).
    private var subtitleDelaySeconds = 0.0

    /// The speed the page asked for, up to what the engine plays at; 0 while the video doesn't play.
    private func applySubtitleRate() {
        subtitles.setPlaying(rate: subtitlesPlaying ? min(speed, Double(engine.maxSupportedRate)) : 0)
    }

    /**
     * The subtitle overlay's clock. An added subtitle runs on the programme's time, which a catch-up's archive
     * from a later minute starts after (`timeshiftOffset`, to within the panel's cut of that minute); the
     * file's own tracks run on its stream's, as the engine's clock does. `active` is the track being picked,
     * which the engine hasn't published yet when its sink runs.
     */
    private func setOverlayTime(_ seconds: Double, active: Int?? = nil) {
        let index = active ?? engine.activeSubtitleTrackIndex
        let external = index.map { $0 >= AetherEngine.externalSubtitleTrackIDBase } ?? false
        subtitles.setTime(seconds + (external ? timeshiftOffset : 0))
    }

    /// A reopened load has landed, or given up on it: on to the link's hold, which plays it.
    private func endLandingHold() {
        guard landingHold else { return }
        landingHold = false
        guard current != nil, !ended else { return }
        if holdingForLink { holdForLink() }
    }

    /**
     * A reopened load: the page's picks as they were. Its added subtitles are added again in order, the
     * page keeping its ids for them where the engine's change (`addedTracks`). Its subtitle pick goes back,
     * else the automatic one; its audio pick went in with the load (`audioSourceStreamIndex`), and a
     * reference track's lines are asked for again. Then the page hears the tracks and picks, once.
     */
    private func restorePicks(_ request: LoadRequest) {
        for i in addedTracks.indices {
            addedTracks[i].engineID = engine.addExternalSubtitleTrack(addedTracks[i].track).id
        }
        let shown: Pick
        switch pageSubtitle {
        case .track(let id)?:
            if let index = Int(id).map(engineSubtitleID), engine.subtitleTracks.contains(where: { $0.id == index }) {
                engine.selectSubtitleTrack(index: index)
                shown = .track(id)
            } else {
                pickSubtitle(request)
                shown = engine.activeSubtitleTrackIndex.map { .track(String(pageSubtitleID($0))) } ?? .off
            }
        case .off?:
            engine.clearSubtitle()
            shown = .off
        case nil:
            pickSubtitle(request)
            shown = engine.activeSubtitleTrackIndex.map { .track(String(pageSubtitleID($0))) } ?? .off
        }
        if let audio = pageAudio, engine.activeAudioTrackIndex != audio.id {
            EngineLogBook.note("[player] reopened: the page's audio track \(audio.id) (\(audio.language ?? "no language")) "
                + "came back as \(engine.activeAudioTrackIndex.map(String.init) ?? "none")")
        }
        EngineLogBook.note("[player] reopened: \(addedTracks.count) added subtitles again, subtitle "
            + "\(pageSubtitle.map { "\($0)" } ?? "picked automatically")")
        // What the page was told stays, as it was: the tracks with its own ids, the subtitle it picked (the
        // engine's report of the selection may come after this, and says the same), and the audio playing.
        restoringPicks = false
        reportTracks()
        switch shown {
        case .track(let id): listener?.playerState(["subtitle": id])
        case .off: listener?.playerState(["subtitle": NSNull()])
        }
        listener?.playerState(["audio": nullable(engine.activeAudioTrackIndex.map(String.init))])
        if let asked = linesAsked { watchLines(track: asked.id, onLines: asked.onLines, resumed: true) }
    }

    /// The engine's id for a subtitle the page knows by `id`: an added one's now, the file's own as they are.
    private func engineSubtitleID(_ id: Int) -> Int {
        addedTracks.first { $0.pageID == id }?.engineID ?? id
    }

    /// The id the page knows the engine's subtitle `id` by.
    private func pageSubtitleID(_ id: Int) -> Int {
        addedTracks.first { $0.engineID == id }?.pageID ?? id
    }

    /// Ends the hold: the video plays (unless the page paused it meanwhile), and its first picture counts.
    private func releaseHold(note: String?) {
        guard holdingForLink else { return }
        holdingForLink = false
        if let note { AudioOutput.notePrimer(note) }
        if !paused { engine.play() }
        if engine.hasFirstFrameReadyForDisplay { firstFrameShown() }
    }

    /// The video shows its first picture and plays: the page stops showing buffering.
    private func firstFrameShown() {
        logStartTiming()
        // The HDMI link widens from its idle stereo once sound plays (Continuous Audio Connection off).
        AudioOutput.playbackStarted()
        // The video's own sound plays alongside the Dolby, then alone, then is paused and played if the
        // link is still at stereo. Once for a load: a rebuild's first picture comes here again.
        if !settledAudioThisLoad {
            settledAudioThisLoad = true
            settleAudio(after: 3)
        }
        catchUpPlayed = true
        mediaSinceReopen = true
        listener?.playerState(["buffering": false, "paused": paused])
        listener?.playerEvent("restart")
    }

    private func failed(_ error: String) {
        guard !ended else { return }
        keepLastVideo(ending: "failed: \(error)")
        ended = true
        // An HLS playlist the live check took for a finished video, which AVPlayer then gave up on, as it
        // does on a live one it's told is finished: once more as live, before the page hears of it.
        // A finished HLS that knows its length failed for its own reasons, and goes to the page.
        if !reloadedAsLive, !engine.isLive, engine.videoRoute == .remoteBypass, !(engine.duration > 0),
           let request = current, !request.isTrailer {
            EngineLogBook.note("[player] AVPlayer gave up on the HLS as a finished video: \(error)")
            start(request, asLive: true)
            return
        }
        let info = engine.errorInfo
        // An origin that answers byte ranges with other bytes, as IPTV catch-up archives do, at the open or
        // mid-video: once more read straight through from its start, before the page hears of it.
        if !reloadedSequentially, info?.kind == .sourceFabricatesRanges, let request = current,
           !request.live, !request.isTrailer, !engine.isLive {
            EngineLogBook.note("[player] the origin answers byte ranges with other bytes: loading again read straight through"
                + "\(request.durationMs == nil ? ", with no length from the page" : "")")
            // An Xtream archive picks up where it was, or where the page asked it to start, from that minute.
            let resume = max(shownSeconds, request.startMs / 1000)
            // Mid-video, the page goes on seeing the same video, its picks kept (`reopenedLoad`).
            start(request, sequential: true, at: Timeshift(request.url) != nil && resume > 1 ? resume : nil,
                  reopen: pageHeardLoaded)
            return
        }
        /*
         * A catch-up from an Xtream archive whose stream broke off once it played: asked for again from where
         * it was, as the same video going on (`reopenedLoad`). What happens to the retry tells the kinds of
         * break apart:
         * - the panel has nothing for that minute (404, 410): on from the minute after;
         * - the panel answered with another error status (a 500 or 502 for a file it lacks): the same place
         *   once more after a wait, then the minute after;
         * - no answer at all (a timeout, a reset, no network): the same place after a wait, 1 s, then 2, 4, 8
         *   and 16, then the failure goes to the page;
         * - a refusal (401, 403, 429): the panel's connection limit, most likely, so the same place after the
         *   same waits, three times, never a skip;
         * - broken again where it had: once more at the same place, as a retry's read refills to about the last
         *   break either way; a second time, the archive is damaged there and the minute after it is next.
         * Past the programme's end it ends as played through, and the page goes on to the channel if it's
         * still on air (patches/web/0123). A certificate rejection or full disk still goes to the page.
         */
        if catchUpPlayed, let request = current, !request.live, !request.isTrailer, !engine.isLive,
           let archive = Timeshift(request.url), Self.catchUpMayRetry(info) {
            let status = info.flatMap { info -> Int? in
                guard info.kind == .sourceRefused || info.kind == .sourceOpenFailed || info.kind == .sourceRateLimited,
                      let code = info.underlyingCode, (400..<600).contains(code) else { return nil }
                return code
            }
            let gap = status == 404 || status == 410
            // The panel refusing a programme that played: its login worked, so this is most likely its connection
            // limit still counting the connection that broke. The same place after a wait, a few times, never a skip.
            let refused = info?.kind == .sourceRateLimited || status == 401 || status == 403 || status == 429
            let failure: CatchUpFailure = refused ? .refused : status != nil ? .status : .noAnswer
            // Where this load's read got, before anything below starts another: a retry that broke short of the
            // last break is the network again, not the archive there.
            noteReached()
            let reached = attemptReached
            // The read runs ahead of the playhead (`catchUpWindowSegments`), and the engine reports the break as
            // the read fails: the break is where the read got, the place to go on from is the playhead.
            let breakAt = max(reached, shownSeconds)
            let next: CatchUpRecovery
            let why: String
            if let last = catchUpRecovery, breakAt < last.breakAt + Self.catchUpProgressSeconds {
                // An open that loaded is the archive answering too: its probe read the minute's media. That
                // matters where the break is a skip's minute boundary, damaged in its first seconds, before the
                // read grows. A drop after the open short of a break that was seen still reads as the network,
                // as `reached` is then short of it.
                let answered = mediaSinceReopen || loadedAt != nil
                let againThere = !refused && answered && reached >= last.breakAt - 1
                // Broken again where it had, a second time: a retry refills its read to about the last break
                // (it sits at the window's end) whether or not the archive is damaged there, so once is the
                // network as likely as the archive.
                let damaged = againThere && last.failure == failure && last.repeats >= 1
                if damaged || (!refused && (gap
                    || (status != nil && last.failure == .status && last.tries >= Self.catchUpStatusTries))) {
                    let past = Double(Int(last.breakAt / 60) + 1) * 60
                    next = CatchUpRecovery(seconds: past, breakAt: past, skips: last.skips + 1, tries: 1)
                    why = damaged ? "it broke again where it had, a second time"
                        : gap ? "the archive has nothing there" : "the panel answered \(status ?? 0) there"
                } else {
                    next = CatchUpRecovery(seconds: max(last.seconds, shownSeconds), breakAt: last.breakAt,
                                           skips: last.skips,
                                           tries: last.failure == failure ? last.tries + 1 : 1,
                                           repeats: againThere && last.failure == failure ? last.repeats + 1 : 0,
                                           failure: failure)
                    why = refused ? "the panel refused it (\(status.map(String.init) ?? "metered"))"
                        : againThere ? "it broke again where it had"
                        : status.map { "the panel answered \($0)" }
                        ?? (answered ? "it broke at \(Int(reached)) s, short of where it had" : "no answer from the archive")
                }
            } else if gap {
                // A seek or a skip into a stretch the panel has nothing for: on from the minute after, at once.
                let past = Double(Int(breakAt / 60) + 1) * 60
                next = CatchUpRecovery(seconds: past, breakAt: past, skips: 1, tries: 1)
                why = "the archive has nothing there"
            } else {
                next = CatchUpRecovery(seconds: shownSeconds, breakAt: breakAt, skips: 0, tries: 1,
                                       failure: failure)
                why = refused ? "the panel refused it (\(status.map(String.init) ?? "metered"))" : "the stream broke off"
            }
            let skipped = next.skips > (catchUpRecovery?.skips ?? 0)
            if Int(next.seconds / 60) >= archive.minutes {
                EngineLogBook.note("[player] catch-up: \(why) (\(error)) with no minute of the archive left: ended")
                health.noteBreak(position: shownSeconds, what: "\(why); no minute of the archive left, ended", skipped: false)
                catchUpRecovery = nil
                holdingForLink = false
                landingHold = false
                restoringPicks = false
                AudioOutput.stopPrimer(after: 0)
                listener?.playerEnded(reason: "eof", error: nil, cause: nil, status: nil)
                if let next = queued { start(next) } else { listener?.playerState(["idle": true, "buffering": false]) }
                return
            }
            if next.skips <= Self.catchUpSkips && next.tries <= (refused ? Self.catchUpRefusedTries : Self.catchUpTries) {
                catchUpRecovery = next
                let wait = Self.catchUpBackoff(next.tries)
                EngineLogBook.note("[player] catch-up: \(why) at \(Int(shownSeconds)) s, read to \(Int(reached)) s (\(error)): its archive again from "
                    + "\(Int(next.seconds)) s in \(Int(wait)) s, try \(next.tries), \(next.skips) minutes skipped")
                health.noteBreak(position: shownSeconds,
                                 what: "\(why); again from \(Int(next.seconds)) s after \(Int(wait)) s, try \(next.tries)",
                                 skipped: skipped)
                // The page goes on seeing buffering through the wait.
                listener?.playerState(["buffering": true])
                let generation = generation
                recoveryWait = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                    guard let self, !Task.isCancelled, generation == self.generation, self.ended,
                          let request = self.current else { return }
                    self.recoveryWait = nil
                    // Not in the background, where the load would open a connection tvOS may suspend.
                    if UIApplication.shared.applicationState == .background {
                        EngineLogBook.note("[player] catch-up: the retry waits for the app to come back")
                        self.retryOnReturn = (request, next.seconds)
                        return
                    }
                    self.start(request, sequential: true, at: next.seconds, reopen: true)
                }
                return
            }
            EngineLogBook.note("[player] catch-up: gave up at \(Int(shownSeconds)) s (\(why), \(error)), "
                + "\(refused ? Self.catchUpRefusedTries : Self.catchUpTries) tries at one place or \(Self.catchUpSkips) minutes skipped")
            health.noteBreak(position: shownSeconds, what: "\(why); gave up", skipped: false)
            catchUpRecovery = nil
            landingHold = false
            restoringPicks = false
        }
        var status: Int?
        if let code = info?.underlyingCode, (400..<600).contains(code),
           info?.kind == .sourceRefused || info?.kind == .sourceRateLimited || info?.kind == .sourceOpenFailed {
            status = code
        }
        NSLog("[player] failed: %@ (%@)", error, info.map { "\($0.kind.rawValue)" } ?? "no kind")
        if current?.isTrailer == true {
            let host = current.flatMap { URL(string: $0.url)?.host } ?? "no host"
            let kind = info.map { "\($0.kind.rawValue)" } ?? "no kind"
            let code = status.map { ", HTTP \($0)" } ?? ""
            let spot = current?.trailerSpot.map { " (\($0))" } ?? ""
            EngineLogBook.note("[trailer] player\(spot): failed from \(host): \(error.prefix(200)) (\(kind)\(code))")
        }
        holdingForLink = false
        AudioOutput.stopPrimer(after: 0)
        listener?.playerEnded(reason: "error", error: error, cause: info?.message, status: status)
        // mpv goes on to the next entry after an error as it does after an end.
        if let next = queued {
            start(next)
        } else {
            listener?.playerState(["idle": true, "buffering": false])
        }
    }

    /// Whether asking a catch-up's archive again can get past its failure: not for a rejected certificate or a
    /// full disk. A refusal (401, 403, a metered origin) is retried a few times after waits, as the programme
    /// played, so its login worked (`catchUpRefusedTries`); a gap in the archive is skipped.
    private static func catchUpMayRetry(_ info: PlaybackErrorInfo?) -> Bool {
        guard let info else { return true }
        switch info.kind {
        case .sourceCertificateRejected, .storageExhausted:
            return false
        default:
            return true
        }
    }

    func stop() {
        flushStartTiming()
        generation += 1
        cancelSubtitlePicks()
        recoveryWait?.cancel()
        recoveryWait = nil
        retryOnReturn = nil
        landingHold = false
        restoringPicks = false
        holdingForLink = false
        loading?.cancel()
        loading = nil
        queued = nil
        let wasPlaying = current != nil && !ended
        if wasPlaying { keepLastVideo(ending: "stopped") }
        endLineWatch()
        current = nil
        ended = true
        engine.stop()
        AudioOutput.stopPrimer(after: 0)
        subtitles.reset()
        subtitles.brightness = 1
        if wasPlaying { listener?.playerEnded(reason: "stop", error: nil, cause: nil, status: nil) }
        listener?.playerState(["idle": true, "buffering": false, "seeking": false])
    }

    func change(_ change: Change) {
        if let paused = change.paused {
            self.paused = paused
            // Held for the link, play waits for `releaseHold`, which reads `paused`.
            if current != nil, !holdingForLink {
                if paused { engine.pause() } else { engine.play() }
            }
            listener?.playerState(["paused": paused])
        }
        if let volume = change.volume { self.volume = volume }
        if let muted = change.muted { self.muted = muted }
        if change.volume != nil || change.muted != nil {
            applyVolume()
            listener?.playerState(["volume": self.volume, "muted": self.muted])
        }
        if let speed = change.speed {
            self.speed = speed
            engine.setRate(Float(speed))
            applySubtitleRate()
            listener?.playerState(["speed": Double(min(Float(speed), engine.maxSupportedRate))])
        }
        if case .track(let id)? = change.audio, let index = Int(id) {
            // By its index, which a load under way may not list yet; the language is for the index's fallback.
            pageAudio = (index, engine.audioTracks.first { $0.id == index }?.language
                ?? (pageAudio?.id == index ? pageAudio?.language : nil))
            if let request = current, Timeshift(request.url) != nil, !engine.isLive,
               engine.isSequentialOrigin || reloadedSequentially {
                // A catch-up read straight through: the engine can't switch its audio, which would read it again
                // from its start, so it's reopened where it is with the track picked (`audioSourceStreamIndex`).
                // A retry waiting takes the pick with it; so does a reopen that already has it.
                guard recoveryWait == nil, !ended, engine.activeAudioTrackIndex != index else { return applyRest(change) }
                EngineLogBook.note("[player] catch-up: audio track \(index) picked; its archive again from \(Int(shownSeconds)) s with it")
                catchUpRecovery = nil
                start(request, sequential: true, at: shownSeconds, reopen: true)
            } else {
                // A switch to a decoded track rebuilds the sound; the Dolby holds the link over the change.
                if primes { AudioOutput.startPrimer() }
                engine.selectAudioTrack(index: index)
                settleAudio(after: 6)
            }
        }
        applyRest(change)
    }

    /// `change`'s subtitle pick and delay, after its audio pick.
    private func applyRest(_ change: Change) {
        if let subtitle = change.subtitle {
            subtitlePickedByPage = true
            pageSubtitle = subtitle
            if !boxed { fullScreenPick = subtitle }
            if current?.isTrailer == true {
                EngineLogBook.note("[player] the page picked the trailer's subtitle: \(subtitle) (\(boxed ? "in its box" : "on the whole screen"))")
            }
            switch subtitle {
            case .track(let id):
                // The page's id, which an added subtitle's engine id may differ from (`addedTracks`).
                if let index = Int(id) { pickSubtitleSettled(engineSubtitleID(index)) }
            case .off:
                subtitlePickCheck?.cancel()
                pendingSubtitlePick?.cancel()
                pendingSubtitlePick = nil
                engine.clearSubtitle()
            }
        }
        if let delay = change.subtitleDelayMs {
            subtitles.delay = delay / 1000
            subtitleDelaySeconds = delay / 1000
            // The software player's picture-in-picture frames carry the subtitles composited into them by
            // the engine, which takes the delay itself; AVPlayer's own renditions can't be moved. A negative
            // delay (an advance) makes the engine read subtitles ahead on a second connection to the source,
            // which an Xtream catch-up's panel may refuse, so a catch-up goes without. The page sends the
            // delay before the load it belongs to, so each load sets it again for its own kind (`start`).
            if current.map({ Timeshift($0.url) == nil }) ?? true {
                engine.setSoftwareSubtitleDelay(delay / 1000)
            }
        }
    }

    private var subtitlePickCheck: Task<Void, Never>?
    private var pendingSubtitlePick: Task<Void, Never>?

    /// Drops a pick still settling and a pick's check under way, as the video they were for goes.
    private func cancelSubtitlePicks() {
        pendingSubtitlePick?.cancel()
        pendingSubtitlePick = nil
        subtitlePickCheck?.cancel()
        subtitlePickCheck = nil
    }
    /// `selectSubtitleAfresh`'s clear and pick are under way, so the page isn't told of the clear.
    private var reselectingSubtitle = false

    /**
     * A pick of the file's own subtitle. The engine decodes embedded tracks from the session's packet store,
     * asking the source for nothing. A bitmap track can also start its forward subtitle prefetcher, a side
     * demuxer on the source; `checkPickedSubtitle` doesn't restart that work on an Xtream catch-up.
     * Picks close together still settle into one, the last, so their decoders aren't rebuilt repeatedly.
     */
    private func pickSubtitleSettled(_ index: Int) {
        pendingSubtitlePick?.cancel()
        let now = CACurrentMediaTime()
        let quiet = now - lastSubtitlePickAt >= Self.subtitlePickSettle
        lastSubtitlePickAt = now
        guard !quiet else {
            pendingSubtitlePick = nil
            engine.selectSubtitleTrack(index: index)
            return checkPickedSubtitle(index)
        }
        subtitlePickCheck?.cancel()
        let generation = generation
        pendingSubtitlePick = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.subtitlePickSettle * 1_000_000_000))
            // The same load's: a pick for the video before, made on the next, picked whatever track had its number.
            guard let self, !Task.isCancelled, generation == self.generation,
                  self.current != nil, !self.ended else { return }
            self.pendingSubtitlePick = nil
            self.lastSubtitlePickAt = CACurrentMediaTime()
            if self.engine.activeSubtitleTrackIndex != index { self.engine.selectSubtitleTrack(index: index) }
            self.checkPickedSubtitle(index)
        }
    }

    private var lastSubtitlePickAt: CFTimeInterval = 0
    /// Picks closer together than this are one run, of which only the last is made.
    private static let subtitlePickSettle: TimeInterval = 0.8

    /**
     * A pick still missing its lines well after it was made: clearing it first drops the packet-store drainer
     * and any forward subtitle prefetcher, then the pick builds them again at the playhead. The forward
     * prefetcher is a source connection for bitmap tracks (and for an advance reach), so this last resort is
     * not used on an Xtream catch-up (`checkPickedSubtitle`). Once per pick (`pickedSubtitleReads`).
     */
    private func selectSubtitleAfresh(_ index: Int) {
        guard index < AetherEngine.externalSubtitleTrackIDBase, !engine.isLive,
              engine.activeSubtitleTrackIndex != nil else {
            return engine.selectSubtitleTrack(index: index)
        }
        reselectingSubtitle = true
        engine.clearSubtitle()
        engine.selectSubtitleTrack(index: index)
        reselectingSubtitle = false
    }

    /**
     * A subtitle of the file's own picked while it plays sometimes showed nothing. The engine decodes
     * a picked track from the packets it has kept of every subtitle stream, around the playhead; mpv,
     * in the desktop app, reads the stream again from the playhead on every pick instead (its
     * "refresh" seek, the buffering you see there). Here a pick still missing a line it should show
     * well after it was made starts the engine's subtitle reader again at the playhead, once
     * (`selectSubtitleAfresh`). A seek to where the video is did nothing for the subtitles (Nov 9 report).
     *
     * With the file's subtitle index (`subtitleIndex()`, read once per file for the subtitle sync) the
     * app knows when the track's lines are, and watches the pick until one of them is on screen
     * (`watchPickedSubtitle`), reading again whenever a line is due and the engine has none there.
     * Without an index, only a pick that has decoded no line at all `pickedSubtitleWait` later is read
     * again. Each outcome goes in the app menu's log.
     */
    private func checkPickedSubtitle(_ index: Int) {
        subtitlePickCheck?.cancel()
        guard index < AetherEngine.externalSubtitleTrackIDBase, !engine.isLive,
              engine.hasFirstFrameReadyForDisplay, let request = current,
              Timeshift(request.url) == nil,
              let track = engine.subtitleTracks.first(where: { $0.id == index }) else { return }
        let generation = generation
        let name = "track \(index) (\(track.codec), \(track.language ?? "no language"))"
        subtitlePickCheck = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.pickedSubtitleLook * 1_000_000_000))
            guard let self, self.pickStillCurrent(index, generation) else { return }
            // Read once per file, a second or so the first time; the sync may have read it already.
            let all = await self.subtitleIndex()
            let indexed = self.current?.url == request.url ? all?[index] : nil
            guard self.pickStillCurrent(index, generation) else { return }
            if let indexed {
                return await self.watchPickedSubtitle(index, generation: generation, name: name, lines: indexed)
            } else {
                guard !self.engine.isSeeking else { return }
                try? await Task.sleep(nanoseconds: UInt64((Self.pickedSubtitleWait - Self.pickedSubtitleLook) * 1_000_000_000))
                guard self.pickStillCurrent(index, generation), !self.engine.isSeeking else { return }
                let lines = self.engine.subtitleCues.count
                guard lines == 0 else {
                    return EngineLogBook.note("[subtitles] \(name) picked: \(lines) lines decoded around the playhead")
                }
                EngineLogBook.note(String(format: "[subtitles] %@ picked: no line decoded in %.0f s and no index; starting its reader again at the playhead",
                                          name, Self.pickedSubtitleWait))
            }
            self.selectSubtitleAfresh(index)
            try? await Task.sleep(nanoseconds: UInt64(Self.pickedSubtitleRestartWait * 1_000_000_000))
            guard self.pickStillCurrent(index, generation) else { return }
            let at = self.engine.sourceTime
            let shown = self.engine.subtitleCues.contains { $0.startTime <= at && $0.endTime > at }
            EngineLogBook.note("[subtitles] \(name) after starting its reader again: \(self.engine.subtitleCues.count) lines decoded, "
                + (shown ? "one on screen" : "none on screen"))
        }
    }

    /**
     * A pick's lines checked against the file's index as it plays, until one of them is on screen as the
     * index has it or `pickedSubtitleWatch` has passed: a switch that showed nothing for a minute had
     * lines due all along, so a look at the moment of the pick alone could miss it. Each line the engine
     * hasn't decoded `pickedSubtitleDue` into it, twice running, starts the track's reader again at the
     * playhead, at most `pickedSubtitleReads` times.
     */
    private func watchPickedSubtitle(_ index: Int, generation: Int, name: String,
                                     lines: [(start: Double, end: Double)]) async {
        let started = CACurrentMediaTime()
        var reads = 0
        var missed = 0
        var reported = false
        while pickStillCurrent(index, generation), CACurrentMediaTime() - started < Self.pickedSubtitleWatch {
            if !engine.isSeeking, engine.state == .playing {
                let now = engine.sourceTime
                // A line under way long enough for its decode to have landed, and not about to end.
                if let due = lines.first(where: { $0.start / 1000 <= now - Self.pickedSubtitleDue && $0.end / 1000 > now + 0.2 }) {
                    let decoded = engine.subtitleCues
                    if decoded.contains(where: { $0.startTime <= now && $0.endTime > now }) {
                        return EngineLogBook.note(String(format: "[subtitles] %@ on screen at %.1f s, the file's line from %.1f s%@",
                                                         name, now, due.start / 1000,
                                                         reads > 0 ? ", after starting its reader again \(reads)×" : ""))
                    }
                    missed += 1
                    // The plain pick's move to the playhead gets its own time first; a restart opens a connection.
                    if missed >= 2, CACurrentMediaTime() - started >= Self.pickedSubtitleRestartAfter {
                        missed = 0
                        guard reads < Self.pickedSubtitleReads else {
                            return EngineLogBook.note(String(format: "[subtitles] %@ still not on screen at %.1f s after starting its reader again %d×; %d lines decoded",
                                                             name, now, reads, decoded.count))
                        }
                        reads += 1
                        EngineLogBook.note(String(format: "[subtitles] %@: the file's line from %.1f s to %.1f s isn't decoded at %.1f s (%d lines are); starting its reader again at the playhead",
                                                  name, due.start / 1000, due.end / 1000, now, decoded.count))
                        selectSubtitleAfresh(index)
                        // A new reader opens the file, finds its place and reads: seconds, not a tick.
                        try? await Task.sleep(nanoseconds: UInt64(Self.pickedSubtitleRestartWait * 1_000_000_000))
                        continue
                    }
                } else {
                    missed = 0
                }
            }
            if !reported {
                reported = true
                EngineLogBook.note("[subtitles] \(name) picked; watching for its lines against the file's index")
            }
            try? await Task.sleep(nanoseconds: UInt64(Self.pickedSubtitleStep * 1_000_000_000))
        }
        guard pickStillCurrent(index, generation) else { return }
        EngineLogBook.note(String(format: "[subtitles] %@: no line of the file's was due in %.0f s of watching",
                                  name, Self.pickedSubtitleWatch))
    }

    private func pickStillCurrent(_ index: Int, _ generation: Int) -> Bool {
        !Task.isCancelled && generation == self.generation && current != nil && !ended
            && engine.activeSubtitleTrackIndex == index
    }

    /// How long after a pick the app looks for its line, against the file's index.
    private static let pickedSubtitleLook: TimeInterval = 0.75
    /// A line starting this soon after the playhead counts as due now.
    private static let pickedSubtitleDue: TimeInterval = 0.75
    /// Without an index, how long a pick has to decode any line before the stream is read again for it.
    private static let pickedSubtitleWait: TimeInterval = 2
    /// How long a pick's lines are watched for, against the index.
    private static let pickedSubtitleWatch: TimeInterval = 120
    /// How often they're looked at.
    private static let pickedSubtitleStep: TimeInterval = 0.5
    /// Restarts of the subtitle reader for one pick, at most: each opens a connection to the source.
    private static let pickedSubtitleReads = 1
    /// How long a restarted subtitle reader gets to open the file, find the playhead and read before
    /// the pick is looked at again (the engine's own budgets: 8 s each for its index read and its seek).
    private static let pickedSubtitleRestartWait: TimeInterval = 8
    /// How long a pick's plain move gets before its reader is restarted.
    private static let pickedSubtitleRestartAfter: TimeInterval = 6

    /// Where the page's skips end (intro, recap, credits), in ms. The engine fetches the bytes each
    /// lands on ahead of the skip while the link has room, as the Android app's player does, so the
    /// skip doesn't wait on a new request. Sent again for every video, and held until the video is
    /// loaded.
    func setSkips(endsMs: [Double]) {
        skipEnds = endsMs
        applySkipLandings()
    }

    private func applySkipLandings() {
        guard current != nil, !ended, !engine.isLive else { return }
        engine.prefetchLandings(atSeconds: skipEnds.map { $0 / 1000 })
    }

    // MARK: Timing

    /// When the current video's load began, its audio session was ready and the engine's load returned,
    /// for `logStartTiming`; and when the last seek was asked, for the seek's own line.
    private var loadBegan: TimeInterval?
    private var audioReadyAt: TimeInterval?
    private var loadedAt: TimeInterval?
    private var seekBegan: TimeInterval?
    private var seekTarget: Double = 0
    /// What happened during the current video's start, in order, in ms from the load: the engine's
    /// startup checkpoints, its first `playing`, and each audio route change with the channels in use.
    private var startMarks: [String] = []
    private var routeWatch: NSObjectProtocol?

    /// Notes a moment of the start for `logStartTiming`, while the start is under way.
    private func markStart(_ what: String) {
        guard let began = loadBegan else { return }
        startMarks.append(String(format: "%@ %.0f", what, (ProcessInfo.processInfo.systemUptime - began) * 1000))
    }

    /// An audio route change during a start: where the HDMI link changes format (stereo PCM to Dolby, say).
    private func watchRouteDuringStart() {
        guard routeWatch == nil else { return }
        routeWatch = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let reason = raw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            let channels = AudioOutput.channelsInUse
            MainActor.assumeIsolated {
                self?.markStart("audio route \(Self.reasonName(reason)) (\(channels) ch)")
            }
        }
    }

    private static func reasonName(_ reason: AVAudioSession.RouteChangeReason?) -> String {
        switch reason {
        case .newDeviceAvailable: return "new device"
        case .oldDeviceUnavailable: return "device gone"
        case .categoryChange: return "category"
        case .override: return "override"
        case .wakeFromSleep: return "wake"
        case .noSuitableRouteForCategory: return "no route"
        case .routeConfigurationChange: return "configuration"
        default: return "change"
        }
    }

    /// One line for the first picture: where the start's time went. The engine's own `open timings` line
    /// beside it splits the engine's load into connect, open and stream info, and the marks say when the
    /// probe, the display's mode switch, the play and the audio route's changes came.
    ///
    /// The line is written `startMarksAfterPicture` after the first picture, so it has the audio route's
    /// changes as the sound starts (and `AudioOutput.playbackStarted`'s asks at 1, 3 and 6 s), or sooner
    /// when the next video starts or the page stops this one.
    private func logStartTiming() {
        guard let began = loadBegan, startTimingLine == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        func ms(_ t: TimeInterval?) -> String { t.map { String(format: "%.0f", ($0 - began) * 1000) } ?? "-" }
        startTimingLine = "[player] start timing (ms from the load): audio session ready \(ms(audioReadyAt)), "
            + "engine loaded \(ms(loadedAt)), first picture \(ms(now))"
            + (holdingForLink ? ", held for the link" : "")
        let generation = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.startMarksAfterPicture) { [weak self] in
            guard let self, generation == self.generation else { return }
            self.flushStartTiming()
        }
    }

    /// The first picture's numbers, waiting for the marks that follow it.
    private var startTimingLine: String?
    private static let startMarksAfterPicture: TimeInterval = 8

    /// Writes the start's line, if the video showed a picture, and ends the marks.
    private func flushStartTiming() {
        if let line = startTimingLine {
            EngineLogBook.note(line + (startMarks.isEmpty ? "" : "; " + startMarks.joined(separator: ", ")))
        }
        startTimingLine = nil
        startMarks = []
        loadBegan = nil
    }

    /// One line for a seek: from the page's ask to the engine saying it is playing again.
    private func logSeekTiming() {
        guard let began = seekBegan else { return }
        seekBegan = nil
        let took = (ProcessInfo.processInfo.systemUptime - began) * 1000
        EngineLogBook.note(String(format: "[player] seek to %.1f s took %.0f ms", seekTarget, took))
    }

    func seek(_ positionMs: Double) {
        guard let request = current else { return }
        let seconds = max(0, positionMs / 1000)
        seekBegan = ProcessInfo.processInfo.systemUptime
        seekTarget = seconds
        landing += 1
        // A catch-up's retries count from where the page now asks for.
        catchUpRecovery = nil
        // A catch-up's retry waiting (`failed`), or its straight read still loading, which would land where the
        // load was asked for once it returns, over this seek: from where the page now asks for, at once.
        if Timeshift(request.url) != nil,
           recoveryWait != nil || (!ended && loadedAt == nil && reloadedSequentially) {
            return start(request, sequential: true, at: seconds, reopen: true)
        }
        // Catch-up from an Xtream archive read straight through: the engine seeks inside what the read holds,
        // and refuses the rest (`seekEvent`), which, as anything before where its address starts, the archive
        // is asked for again from.
        if !ended, !engine.isLive, engine.isSequentialOrigin || reloadedSequentially, Timeshift(request.url) != nil {
            let within = seconds - timeshiftOffset
            guard within >= 0 else { return start(request, sequential: true, at: seconds, reopen: true) }
            timeshiftSeek = seconds
            let generation = generation
            Task { [weak self] in
                await self?.engine.seek(to: within)
                // Held to land (`landingHold`), the page's seek took the landing's place; a refused one has
                // started another load, with a hold of its own.
                guard let self, generation == self.generation else { return }
                self.endLandingHold()
            }
            return
        }
        // A live channel's seek lands inside its rewind window, which the engine keeps it to.
        Task { [weak self] in await self?.engine.seek(to: seconds) }
    }

    /// The page's Go live inside a live channel's rewind window: back to its edge, without opening it again.
    func goLive() {
        guard current != nil, !ended, engine.isLive else { return }
        Task { [weak self] in await self?.engine.seekToLiveEdge() }
    }

    /// The engine's word on a seek: one a catch-up's read doesn't hold asks its archive for that minute.
    private func seekEvent(_ event: SeekEvent) {
        guard let wanted = timeshiftSeek else { return }
        switch event.outcome {
        case .rejected(.sourceNotSeekable):
            timeshiftSeek = nil
            guard let request = current, !ended else { return }
            EngineLogBook.note(String(format: "[player] catch-up: %.0f s isn't in what the read holds", wanted))
            start(request, sequential: true, at: wanted, reopen: true)
        case .landed, .stalled, .superseded, .rejected:
            timeshiftSeek = nil
        case .began:
            break
        }
    }

    /// A catch-up asked for again from the minute a seek fell in: on to the second asked for once the read
    /// holds it, which a straight read reaches at the link's speed. Given up after `landWait`.
    /// Held paused to land (`landingHold`), a read that stops growing for `heldLandStall` plays meanwhile, as
    /// before the hold, in case the paused video stopped its read-ahead; it lands when the read gets there.
    private func land(within seconds: Double) {
        landing += 1
        let generation = self.generation, token = self.landing
        Task { [weak self] in
            let began = ProcessInfo.processInfo.systemUptime
            var until = began + Self.landWait
            // From the read's first growth: its first bytes can take a while, which `landWait` bounds.
            var grew: (at: TimeInterval, buffered: Double)?
            while ProcessInfo.processInfo.systemUptime < until {
                guard let self, generation == self.generation, token == self.landing, !self.ended else { return }
                let buffered = self.engine.clock.bufferedPosition
                if buffered >= seconds + 1 { break }
                let now = ProcessInfo.processInfo.systemUptime
                if buffered > (grew?.buffered ?? 0) {
                    grew = (now, buffered)
                    // The archive answered with media, even with the video held (`mediaSinceReopen`).
                    self.mediaSinceReopen = true
                    self.noteReached()
                    // A read still on its way there gets there: a slow link takes longer than `landWait`, and a
                    // seek before the read holds the place is refused, the position going back to the minute's
                    // start. Up to `landWaitLongest` in all.
                    until = min(max(until, now + Self.heldLandStall), began + Self.landWaitLongest)
                } else if self.landingHold, let grew, now - grew.at >= Self.heldLandStall {
                    EngineLogBook.note(String(format: "[player] catch-up: the read stopped at %.0f s of %.0f s while held to land; playing meanwhile",
                                              buffered, seconds))
                    self.endLandingHold()
                    until = now + Self.landWait
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard let self, generation == self.generation, token == self.landing, !self.ended else { return }
            await self.engine.seek(to: seconds)
            // Landed, or as near as the read got in `landWait`: a reopened load plays from here.
            guard generation == self.generation, token == self.landing else { return }
            self.endLandingHold()
        }
    }

    private static let landWait: TimeInterval = 15
    /// The longest a landing waits on a read that keeps growing.
    private static let landWaitLongest: TimeInterval = 60
    /// How long a held landing waits on a read that has stopped growing before it plays meanwhile.
    private static let heldLandStall: TimeInterval = 3
    /// The landing under way, which a newer seek of the page's drops.
    private var landing = 0

    /// The length the page is told: a catch-up's whole programme, wherever its address now starts.
    private func shownDurationMs(_ duration: Double) -> Double {
        guard timeshiftMinutes > 0 else { return duration * 1000 }
        return current?.durationMs ?? (duration + timeshiftOffset) * 1000
    }

    /**
     * A live channel's rewind window, for the page's seek bar over it (patches/web/0103), in whole seconds
     * on the position's axis. Sent as it changes; none while it's shorter than `liveRangeLeast`, which is
     * also when AVPlayer reads a playlist with no window of its own, nor for a channel loaded with the
     * page's Live TV rewind Off (`rewindsLive`).
     */
    private func liveRangeChanged(_ range: ClosedRange<Double>?) {
        guard current != nil, !ended, engine.isLive else { return }
        let next = range.flatMap { r -> (start: Int, end: Int)? in
            guard rewindsLive else { return nil }
            guard r.lowerBound.isFinite, r.upperBound.isFinite else { return nil }
            let start = Int(r.lowerBound.rounded(.up)), end = Int(r.upperBound.rounded(.down))
            return end - start >= Self.liveRangeLeast ? (start, end) : nil
        }
        guard next?.start != lastLiveRange?.start || next?.end != lastLiveRange?.end else { return }
        let had = lastLiveRange != nil
        lastLiveRange = next
        if let next {
            let update: Message = ["liveRange": ["startMs": Double(next.start) * 1000, "endMs": Double(next.end) * 1000]]
            if boxed && had {
                heldWhileBoxed.merge(update) { _, new in new }
            } else {
                heldWhileBoxed.removeValue(forKey: "liveRange")
                listener?.playerState(update)
            }
        } else if had {
            heldWhileBoxed.removeValue(forKey: "liveRange")
            listener?.playerState(["liveRange": NSNull()])
        }
    }

    /// From the server, or a file the user added, shown in place of track `replace`.
    func addSubtitle(_ url: URL, title: String?, language: String?, replace: Int?, pageURL: String?) {
        guard current != nil else { return }
        // `replace` is the page's id for the track, which the engine may know by another (`addedTracks`).
        if let replace, replace >= AetherEngine.externalSubtitleTrackIDBase {
            engine.removeExternalSubtitleTrack(id: engineSubtitleID(replace))
            addedTracks.removeAll { $0.pageID == replace }
        }
        let format = ["srt", "ass", "ssa", "vtt", "sup"].first { url.pathExtension.lowercased() == $0 }
        // What was added, for the app menu's report beside the engine's `sidecar decode failed` if it fails.
        EngineLogBook.note("[subtitles] adding \(url.isFileURL ? "a file the user added" : Self.shortened(url)) as \(format ?? "an unnamed format")")
        let added = ExternalSubtitleTrack(
            url: url,
            name: title.flatMap { $0.isEmpty ? nil : $0 },
            language: language.flatMap { $0.isEmpty ? nil : $0 },
            formatHint: format
        )
        let track = engine.addExternalSubtitleTrack(added)
        let pageID = nextAddedPageID
        nextAddedPageID += 1
        addedTracks.append((pageID, track.id, added, pageURL))
        engine.selectSubtitleTrack(index: track.id)
        // Shown as it's added, so it's the page's pick from here: a late repick by the mode
        // (`repickLateSubtitles`, `framed`) mustn't replace it.
        subtitlePickedByPage = true
        pageSubtitle = .track(String(pageID))
        if !boxed { fullScreenPick = .track(String(pageID)) }
        reportTracks()
    }

    func setStyle(_ style: Style) {
        switch style.fit {
        case .fit: engine.videoGravity = .resizeAspect
        case .crop: engine.videoGravity = .resizeAspectFill
        case .stretch: engine.videoGravity = .resize
        }
        subtitles.setStyle(style)
    }

    func setSettings(_ next: PlayerSettings) {
        let old = settings
        settings = next
        applySubtitleBrightness()
        guard current != nil, !ended else { return }
        // The rest is read at the next load.
        if next.audioDelayMs != old.audioDelayMs { engine.setAudioDelay(next.audioDelayMs / 1000) }
        if next.audioChannels != old.audioChannels || next.dialogueBoost != old.dialogueBoost
            || next.nightMode != old.nightMode {
            engine.setAudioShaping(shaping)
        }
        // Before the load returns, `loaded` takes it up.
        if loadedAt != nil { applyUpscaling() }
    }

    /**
     * The page's subtitle brightness in HDR (patches/web/0126) on the overlay while the TV shows the video
     * in HDR10, HDR10+, HLG or Dolby Vision (`hdrType`, as the TV's mode, so an HDR10 video tone mapped or a
     * Dolby Vision one played as its base layer still counts); full brightness for SDR and with nothing
     * playing. Read again as the route or the first picture changes, and with each `player-settings`.
     */
    private func applySubtitleBrightness() {
        let hdr = current != nil && !ended && Self.hdrType(engine.videoFormat) != nil
        subtitles.brightness = hdr ? CGFloat(settings.hdrSubtitleBrightness / 100) : 1
    }

    /// What the playing video was loaded with for `upscalesLowResolutionVideo`.
    private var loadedUpscaling = false
    /// And whether it asked for the line-art scaler (`upscaleScaler`).
    private var loadedLineArt = false
    /// And for `upscalesFullHDVideo`, the page's Upscale 1080p video.
    private var loadedFullHD = false
    /// The upscaling the engine refused to rebuild this video with (`applyUpscaling`); cleared by the next load.
    private var refusedUpscaling: (low: Bool, lineArt: Bool, fullHD: Bool)?

    /**
     * The page's upscaling changed for what plays (its shortcut, Anime upscaling, Upscale other video or
     * Upscale 1080p video, or settings that came after the load had read them): the engine rebuilds the
     * session at the playhead with it, as a change of route needs. A refusal (a session it can't rebuild in
     * place) leaves the video as it plays.
     */
    private func applyUpscaling() {
        // A catch-up goes by Upscale live channels, read at its load as a channel's is (`options`), so the
        // video switches don't rebuild it.
        guard let request = current, !ended, !engine.isLive, !request.isTrailer, !request.isCatchUp else { return }
        let wanted = settings.upscaling
        let lineArt = settings.upscalingAnime
        let fullHD = settings.upscalingFullHD
        guard wanted != loadedUpscaling || (wanted && lineArt != loadedLineArt) || fullHD != loadedFullHD else { return }
        // The engine refused this very change on this video (below): not asked again with every settings message.
        if let refused = refusedUpscaling, refused == (low: wanted, lineArt: lineArt, fullHD: fullHD) { return }
        let before = (loadedUpscaling, loadedLineArt, loadedFullHD)
        loadedUpscaling = wanted
        loadedLineArt = lineArt
        loadedFullHD = fullHD
        let generation = generation
        let name = URL(string: request.url).map(Self.shortened) ?? "the video"
        EngineLogBook.note("[player] upscaling \(wanted ? (lineArt ? "on, line art" : "on") : "off"), "
            + "1080p \(fullHD ? "on" : "off") for \(name)")
        // The engine's reload where it is can't pick up a straight read partway: its archive again from here,
        // which reads the settings afresh (`options`).
        if catchUpReadsStraight {
            return start(request, sequential: true, at: shownSeconds, reopen: true)
        }
        Task { [weak self] in
            do {
                try await self?.engine.reloadAtCurrentPosition {
                    $0.upscalesLowResolutionVideo = wanted
                    $0.upscaleScaler = lineArt ? .lineArt : .automatic
                    $0.upscalesFullHDVideo = fullHD
                }
                guard let self, generation == self.generation, !self.ended else { return }
                if self.paused { self.engine.pause() } else { self.engine.play() }
            } catch is CancellationError {
            } catch {
                EngineLogBook.note("[player] upscaling not changed: \(error.localizedDescription)")
                // What plays is what it was, which the report goes by; the same change isn't tried again until
                // the settings differ from it or another video loads.
                guard let self, generation == self.generation else { return }
                (self.loadedUpscaling, self.loadedLineArt, self.loadedFullHD) = before
                self.refusedUpscaling = (low: wanted, lineArt: lineArt, fullHD: fullHD)
            }
        }
    }

    private func applyVolume() {
        engine.volume = muted ? 0 : Float(min(1, max(0, volume)))
    }

    // MARK: Subtitle choice

    /**
     * The page's subtitle mode, as mpv's options for it pick: `default` the
     * first preferred language, else the file's default track, else forced
     * ones; `always` falls back to any track; `smart` shows only forced ones
     * when the audio is already in a preferred language; `forced` only a
     * forced one; `none` none.
     *
     * "Forced" is the page's reading of a track (`subtitleType` in its
     * `lib/subtitles/tracks.ts`): the file's flag, or a title that says forced
     * or signs and songs, which anime releases often leave unflagged
     * (`isForcedLike`). A forced track is taken in the audio's language, else in
     * a preferred subtitle language (a Signs & Songs track in English over
     * Japanese audio is that), else with no language; never one in another
     * language, which would subtitle the film's foreign lines in a language not chosen.
     */
    private func pickSubtitle(_ request: LoadRequest) {
        lastPickedOver = (engine.subtitleTracks.count, engine.activeSubtitleTrackIndex)
        // A trailer playing by itself (the hero, a card, a title page's backdrop) shows no subtitles. On
        // AVPlayer the captions are AVPlayer's to draw, beyond the app's overlay the page hides there,
        // and it picks them itself by the system's caption settings: that choice is turned off too.
        if request.isTrailer && boxed {
            EngineLogBook.note("[player] trailer subtitles in its box: none (\(engine.subtitleTracks.count) tracks listed)")
            if request.playsOnAVPlayer { silenceAVPlayerCaptions() }
            engine.clearSubtitle()
            return
        }
        let tracks = engine.subtitleTracks.filter { !$0.isExternal }
        let audioLanguage = engine.audioTracks.first { $0.id == engine.activeAudioTrackIndex }?.language
        let wanted = request.subtitleLanguages
        func speaks(_ track: TrackInfo, _ code: String?) -> Bool {
            guard let code, let language = track.language else { return false }
            return Self.sameLanguage(language, code)
        }
        func preferred() -> TrackInfo? {
            for code in wanted {
                if let track = tracks.first(where: { speaks($0, code) && !Self.isForcedLike($0) }) ?? tracks.first(where: { speaks($0, code) }) {
                    return track
                }
            }
            return nil
        }
        func forcedPick() -> TrackInfo? {
            let candidates = tracks.filter(Self.isForcedLike)
            if let track = candidates.first(where: { speaks($0, audioLanguage) }) { return track }
            for code in wanted {
                if let track = candidates.first(where: { speaks($0, code) }) { return track }
            }
            // No language as the page reads it: none given, or und, mul and zxx, which the engine passes
            // through unchanged (it only fills in a disc's), and the track list leaves out (`noLanguages`).
            return candidates.first(where: { Self.hasNoLanguage($0) })
        }
        let forced = forcedPick()
        var pick: TrackInfo?
        switch request.subtitleMode {
        case .none:
            pick = nil
        case .forced:
            // As mpv's `subs-fallback-forced`, with the page's reading of what is forced and its subtitle
            // languages too, for a Signs & Songs track over audio that isn't in them.
            pick = forced
        case .always:
            pick = preferred() ?? tracks.first { $0.isDefault } ?? tracks.first
        case .smart:
            let audioWanted = wanted.contains { code in audioLanguage.map { Self.sameLanguage($0, code) } ?? false }
            pick = audioWanted ? forced : preferred() ?? forced
        case .default:
            pick = preferred() ?? tracks.first { $0.isDefault && !Self.isForcedLike($0) } ?? forced
        }
        if request.isTrailer {
            let listed = tracks.map { "\($0.id) \($0.language ?? "no language")\(Self.isForcedLike($0) ? " forced" : "")\($0.isDefault ? " default" : "")" }
            EngineLogBook.note("[player] trailer subtitles on the whole screen: mode \(request.subtitleMode.rawValue), "
                + "wanted \(wanted.isEmpty ? "none" : wanted.joined(separator: ",")), tracks [\(listed.joined(separator: "; "))], "
                + "active \(engine.activeSubtitleTrackIndex.map(String.init) ?? "none"), picked \(pick.map { String($0.id) } ?? "none")")
        }
        if let pick {
            if engine.activeSubtitleTrackIndex != pick.id { engine.selectSubtitleTrack(index: pick.id) }
        } else if engine.activeSubtitleTrackIndex != nil {
            engine.clearSubtitle()
        }
        // A trailer on AVPlayer, on the whole screen, with the mode picking nothing: AVPlayer's own pick by
        // the system's caption settings, as another player shows it. A caption track often has no language,
        // which the mode goes by, and a box this AVPlayer showed a trailer in turned that pick off (the
        // engine keeps one AVPlayer from load to load). Subtitles set to None stay off.
        if pick == nil, request.isTrailer, request.playsOnAVPlayer, request.subtitleMode != .none {
            restoreAVPlayerCaptions()
        }
    }

    /**
     * The page moved the video into a box of its own or onto the whole screen. A trailer that plays on
     * (one playing by itself, opened into the trailer player, or that player going back to the page)
     * shows no subtitles in the box, and on the whole screen what the page picked there before, else
     * the track the page's subtitle mode picks.
     */
    func framed(_ isBoxed: Bool) {
        guard isBoxed != boxed else { return }
        boxed = isBoxed
        if !isBoxed, !heldWhileBoxed.isEmpty {
            let held = heldWhileBoxed
            heldWhileBoxed = [:]
            if current != nil, !ended { listener?.playerState(held) }
        }
        guard let request = current, request.isTrailer, !ended else { return }
        EngineLogBook.note("[player] trailer moved \(isBoxed ? "into a box" : "onto the whole screen")"
            + "\(loadedAt == nil ? " while loading" : "")\(fullScreenPick.map { ", the page's pick there was \($0)" } ?? "")")
        guard loadedAt != nil else { return }
        if !isBoxed, let pick = fullScreenPick {
            switch pick {
            case .track(let id):
                if let index = Int(id) { pickSubtitleSettled(engineSubtitleID(index)) }
            case .off:
                engine.clearSubtitle()
            }
            return
        }
        // The page's last pick was for the other place; on the whole screen the mode picks afresh.
        subtitlePickedByPage = false
        pickSubtitle(request)
    }

    /// AVPlayer chooses captions by the system's settings again, and picks for the item now.
    private func restoreAVPlayerCaptions() {
        guard let player = engine.currentAVPlayer, let item = player.currentItem else { return }
        player.appliesMediaSelectionCriteriaAutomatically = true
        Task { @MainActor in
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) else {
                EngineLogBook.note("[player] trailer captions: AVPlayer lists no caption group")
                return
            }
            item.selectMediaOptionAutomatically(in: group)
            let shown = item.currentMediaSelection.selectedMediaOption(in: group)?.displayName ?? "none"
            EngineLogBook.note("[player] trailer captions on the whole screen: AVPlayer's own pick by the system's settings, \(shown)")
        }
    }

    /// AVPlayer stops choosing captions by the system's settings, and shows none.
    private func silenceAVPlayerCaptions() {
        guard let player = engine.currentAVPlayer else { return }
        player.appliesMediaSelectionCriteriaAutomatically = false
        guard let item = player.currentItem else { return }
        Task { @MainActor in
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) else { return }
            item.select(nil, in: group)
        }
    }

    /**
     * A trailer on AVPlayer listed its subtitle tracks, or AVPlayer picked one, after the app's pick at
     * the load: the app picks again by the page's subtitle mode, unless the page has picked since.
     */
    private func repickLateSubtitles() {
        guard let request = current, !ended, loadedAt != nil, request.playsOnAVPlayer,
              !subtitlePickedByPage else { return }
        let now = (tracks: engine.subtitleTracks.count, active: engine.activeSubtitleTrackIndex)
        if let last = lastPickedOver, last.tracks == now.tracks, last.active == now.active { return }
        pickSubtitle(request)
    }

    /**
     * A subtitle track the page counts as forced (`forcedOnly` over its `subtitleType`): flagged forced, or
     * its title says forced, or signs or songs (`Signs & Songs`), which files often flag neither. A track
     * titled commentary never is. The page's own correction can't make up for a track the app leaves off:
     * it only refines one the app has already turned on.
     */
    static func isForcedLike(_ track: TrackInfo) -> Bool {
        let title = track.name.lowercased()
        func says(_ pattern: String) -> Bool { title.range(of: pattern, options: .regularExpression) != nil }
        if says(#"\bcommentary\b"#) { return false }
        return track.isForced || says(#"\b(signs?|songs?)\b"#) || says(#"\bforced\b"#)
    }

    /// `en` and `eng`, or `pt` and `pt-BR`, as mpv matches them.
    static func sameLanguage(_ a: String, _ b: String) -> Bool {
        let a = a.lowercased(), b = b.lowercased()
        if a == b { return true }
        // `pt-BR` and `pt_BR` (the underscore is how Android and some muxers write it).
        let isSeparator: (Character) -> Bool = { $0 == "-" || $0 == "_" }
        let baseA = a.split(whereSeparator: isSeparator).first.map(String.init) ?? a
        let baseB = b.split(whereSeparator: isSeparator).first.map(String.init) ?? b
        if baseA == baseB { return true }
        let short = baseA.count < baseB.count ? baseA : baseB
        let long = baseA.count < baseB.count ? baseB : baseA
        return short.count == 2 && long.count == 3 && (Self.twoToThree[short] ?? []).contains(long)
    }

    /**
     * The ISO 639-1 codes and their ISO 639-2 forms (both the bibliographic and the terminological where
     * they differ), written out rather than matched by prefix: a prefix rule would join `ar` with `arm`
     * (Armenian), `ta` with `tat` (Tatar) and `ka` with `kan` (Kannada). A language missing here matches
     * only itself and its own two- or three-letter form with the same letters. Keys are unique, as a
     * dictionary literal with a repeated key stops the app.
     */
    private static let twoToThree: [String: Set<String>] = [
        "af": ["afr"], "am": ["amh"], "az": ["aze"], "be": ["bel"], "bs": ["bos"], "eo": ["epo"],
        "gd": ["gla"], "gu": ["guj"], "jv": ["jav"], "kk": ["kaz"], "km": ["khm"], "kn": ["kan"],
        "ku": ["kur"], "ky": ["kir"], "la": ["lat"], "lb": ["ltz"], "lo": ["lao"], "mg": ["mlg"],
        "mi": ["mao", "mri"], "ml": ["mal"], "mn": ["mon"], "mr": ["mar"], "mt": ["mlt"], "my": ["bur", "mya"],
        "nb": ["nob"], "ne": ["nep"], "nn": ["nno"], "pa": ["pan"], "ps": ["pus"], "sd": ["snd"],
        "si": ["sin"], "so": ["som"], "sw": ["swa"], "tg": ["tgk"], "tk": ["tuk"], "uz": ["uzb"],
        "yi": ["yid"], "yo": ["yor"], "zu": ["zul"],
        "en": ["eng"], "es": ["spa"], "fr": ["fre", "fra"], "de": ["ger", "deu"], "it": ["ita"],
        "pt": ["por"], "nl": ["dut", "nld"], "sv": ["swe"], "no": ["nor", "nob", "nno"], "da": ["dan"],
        "fi": ["fin"], "pl": ["pol"], "cs": ["cze", "ces"], "sk": ["slo", "slk"], "hu": ["hun"],
        "ro": ["rum", "ron"], "el": ["gre", "ell"], "tr": ["tur"], "ru": ["rus"], "uk": ["ukr"],
        "ja": ["jpn"], "ko": ["kor"], "zh": ["chi", "zho"], "ar": ["ara"], "he": ["heb"], "hi": ["hin"],
        "th": ["tha"], "vi": ["vie"], "id": ["ind"], "ms": ["may", "msa"], "fa": ["per", "fas"],
        "bg": ["bul"], "hr": ["hrv"], "sr": ["srp"], "sl": ["slv"], "et": ["est"], "lv": ["lav"],
        "lt": ["lit"], "is": ["ice", "isl"], "ca": ["cat"], "eu": ["baq", "eus"], "gl": ["glg"],
        "cy": ["wel", "cym"], "ga": ["gle"], "sq": ["alb", "sqi"], "mk": ["mac", "mkd"], "hy": ["arm", "hye"],
        // Filipino and Tagalog are one language for a subtitle's purposes, as players treat them.
        "ka": ["geo", "kat"], "ta": ["tam"], "te": ["tel"], "bn": ["ben"], "ur": ["urd"], "tl": ["tgl", "fil"],
    ]

    // MARK: Reports

    private func watch() {
        engine.$state
            .sink { [weak self] state in self?.stateChanged(state) }
            .store(in: &watching)
        engine.$isBuffering
            .removeDuplicates()
            .sink { [weak self] buffering in
                // Held for the link, the page goes on seeing the load's buffering.
                guard let self, self.current != nil, !self.ended, !self.holdingForLink else { return }
                self.listener?.playerState(["buffering": buffering])
                // Waiting for data mid-play; a seek, a load and a track switch's reload wait too, by design.
                if buffering, self.engine.hasFirstFrameReadyForDisplay, !self.engine.isSeeking,
                   self.engine.state == .playing || self.engine.state == .paused {
                    self.health.stalled(position: self.engine.clock.currentTime,
                                        softwareRoute: self.engine.videoRoute == .software,
                                        producerSlow: EngineLogBook.producerSlow(since: self.health.startedAt),
                                        objectAudio: self.engine.liveTelemetry?.objectAudio != nil)
                    if let stall = self.health.stallRecord.last {
                        let time = DateFormatter.localizedString(from: stall.at, dateStyle: .none, timeStyle: .medium)
                        let name = self.title ?? self.current.flatMap { URL(string: $0.url)?.lastPathComponent } ?? "?"
                        EngineLogBook.noteStall("\(time), \(name): \(stall.verdict) (\(stall.figures))")
                    }
                }
            }
            .store(in: &watching)
        engine.diagnostics.$liveTelemetry
            .compactMap { $0 }
            .sink { [weak self] telemetry in
                guard let self, self.current != nil, !self.ended else { return }
                let playing = self.engine.state == .playing && !self.engine.isBuffering
                self.health.record(telemetry, playing: playing, at: ProcessInfo.processInfo.systemUptime)
            }
            .store(in: &watching)
        engine.$isSeeking
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] seeking in
                // A reopened load's own landing seek isn't the page's (`landingHold`).
                guard let self, self.current != nil, !self.ended, !self.landingHold else { return }
                self.listener?.playerState(["seeking": seeking])
                // mpv's playback-restart: playing again after a seek.
                if !seeking {
                    self.logSeekTiming()
                    self.listener?.playerEvent("restart")
                }
            }
            .store(in: &watching)
        // The engine's startup checkpoints (the probe, the display's mode switch, the session) and its
        // first `playing`, for the start's line (`logStartTiming`).
        engine.$startupProgress
            .compactMap { $0?.checkpoint }
            .removeDuplicates()
            .sink { [weak self] checkpoint in self?.markStart("\(checkpoint)") }
            .store(in: &watching)
        engine.$state
            .map { $0 == .playing }
            .removeDuplicates()
            .sink { [weak self] playing in if playing { self?.markStart("playing") } }
            .store(in: &watching)
        engine.$hasFirstFrameReadyForDisplay
            .removeDuplicates()
            .sink { [weak self] ready in
                guard let self, ready, self.current != nil, !self.ended else { return }
                // A picture ready is the archive answering, held or not (`mediaSinceReopen`).
                self.mediaSinceReopen = true
                // Held for the link, the first picture counts once the video plays (`releaseHold`).
                guard !self.holdingForLink else { return }
                self.firstFrameShown()
            }
            .store(in: &watching)
        engine.$duration
            .removeDuplicates()
            .sink { [weak self] duration in
                guard let self, self.current != nil, !self.ended, duration > 0 else { return }
                let update: Message = ["durationMs": self.shownDurationMs(duration)]
                // A boxed live channel's length grows with it (`heldWhileBoxed`).
                if self.boxed && self.engine.isLive && self.durationSent {
                    self.heldWhileBoxed.merge(update) { _, new in new }
                    return
                }
                self.durationSent = true
                self.heldWhileBoxed.removeValue(forKey: "durationMs")
                self.listener?.playerState(update)
            }
            .store(in: &watching)
        engine.clock.$currentTime
            .sink { [weak self] seconds in self?.positionChanged(seconds) }
            .store(in: &watching)
        engine.clock.$seekableLiveRange
            .sink { [weak self] range in self?.liveRangeChanged(range) }
            .store(in: &watching)
        engine.seekEvents
            .sink { [weak self] event in self?.seekEvent(event) }
            .store(in: &watching)
        engine.clock.$sourceTime
            .sink { [weak self] seconds in self?.setOverlayTime(seconds) }
            .store(in: &watching)
        // The clock is read about every 0.1 s: while the video plays, the overlay runs its time on between them.
        // A seek takes the engine back to `.playing` before it has landed, with `isSeeking` still set: the
        // picture is frozen then, and the subtitles from before the seek mustn't run on over it.
        Publishers.CombineLatest3(engine.$state, engine.$isBuffering, engine.$isSeeking)
            .sink { [weak self] state, buffering, seeking in
                self?.subtitlesPlaying = state == .playing && !buffering && !seeking
                self?.applySubtitleRate()
            }
            .store(in: &watching)
        // A switch between the file's own subtitle and an added one moves the overlay's clock at once.
        engine.$activeSubtitleTrackIndex
            .removeDuplicates()
            .sink { [weak self] index in
                guard let self else { return }
                self.setOverlayTime(self.engine.clock.sourceTime, active: index)
            }
            .store(in: &watching)
        engine.$subtitleCues
            .sink { [weak self] cues in self?.subtitles.setCues(cues) }
            .store(in: &watching)
        // The file's attached fonts, for libass. Since engine 7.75 (AE#1129) a Matroska file's are read once
        // its first frame is up rather than at open, so they can come after the load; a new set starts the
        // ASS track over with them (`SubtitleOverlay.setFonts`). On a held source connection, the default
        // here, the engine still reads them at open.
        engine.$fontAttachments
            .removeDuplicates()
            .sink { [weak self] fonts in self?.subtitles.setFonts(fonts) }
            .store(in: &watching)
        // Whether the track's cues are ASS event lines, and the header libass styles them with: an
        // embedded track's from the container, a file's from its own decode.
        Publishers.CombineLatest3(engine.$activeSubtitleTrackIndex, engine.$sidecarASSHeader, engine.$subtitleTracks)
            .sink { [weak self] index, sidecarHeader, tracks in
                let track = index.flatMap { id in tracks.first { $0.id == id } }
                let isASS = track.map { ["ass", "ssa"].contains($0.codec.lowercased()) } ?? false
                let header = track.flatMap { $0.isExternal ? sidecarHeader : $0.assHeader }
                self?.subtitles.setASSTrack(id: index, raw: isASS || header != nil, header: header)
            }
            .store(in: &watching)
        Publishers.CombineLatest(engine.$audioTracks, engine.$subtitleTracks)
            .dropFirst()
            .sink { [weak self] _, _ in
                // The values arrive before the engine stores them; read them once it has.
                DispatchQueue.main.async {
                    self?.reportTracks()
                    self?.repickLateSubtitles()
                }
            }
            .store(in: &watching)
        // AVPlayer's own pick, which the engine mirrors once the item is ready (AE#154).
        engine.$activeSubtitleTrackIndex
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                DispatchQueue.main.async { self?.repickLateSubtitles() }
            }
            .store(in: &watching)
        // A reopened load's picks reach the page once they're back (`restorePicks`), not the load's empty ones.
        engine.$activeAudioTrackIndex
            .removeDuplicates()
            .sink { [weak self] index in
                guard let self, self.current != nil else { return }
                if !self.restoringPicks { self.listener?.playerState(["audio": nullable(index.map(String.init))]) }
                DispatchQueue.main.async { self.reportPassthrough() }
            }
            .store(in: &watching)
        engine.$activeSubtitleTrackIndex
            .removeDuplicates()
            .sink { [weak self] index in
                guard let self, self.current != nil, !self.reselectingSubtitle, !self.restoringPicks else { return }
                // An added subtitle by the page's id for it (`addedTracks`).
                self.listener?.playerState(["subtitle": nullable(index.map { String(self.pageSubtitleID($0)) })])
            }
            .store(in: &watching)
        engine.$audioDelivery
            .removeDuplicates()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.reportPassthrough() } }
            .store(in: &watching)
        engine.$mediaChapters
            .dropFirst()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.reportChapters() } }
            .store(in: &watching)
        // The TV's mode is often settled after the first picture (the engine's panel probe, a late HDR10+
        // or Dolby Vision label), so the subtitle brightness in HDR follows it. (AIOStreamsTVOS)
        engine.$videoFormat
            .removeDuplicates()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.applySubtitleBrightness() } }
            .store(in: &watching)
        // The picture's rectangle moves with the route and the video's size.
        Publishers.Merge3(
            engine.$videoRoute.map { _ in () },
            engine.$softwareDisplaySize.map { _ in () },
            engine.$hasFirstFrameReadyForDisplay.map { _ in () }
        )
        .sink { [weak self] in
            DispatchQueue.main.async {
                self?.subtitles.setNeedsLayout()
                // The TV's mode is known with the first picture, and can change with the route.
                self?.applySubtitleBrightness()
            }
        }
        .store(in: &watching)
    }

    /// How long after the Dolby stops `settleAudio` pauses the video, and for how long: 5 s and 1 s, as
    /// measured to work. 2 s and 0.3 s left the soundbar at stereo PCM until a second pause and play by hand.
    private static let reopenAfterPrimer: TimeInterval = 5
    private static let reopenPause: TimeInterval = 1

    /// The file gets the Dolby primer and `settleAudio`'s pause and play: everything but a trailer, while
    /// the app menu's switch for them is on (`AudioOutput.primerEnabled`, off by default).
    private var primes: Bool { current?.isTrailer != true && AudioOutput.primerEnabled }

    /**
     * Ends the Dolby primer `after` seconds from now, then, for sound the Apple TV decodes over more
     * than 2 channels, pauses and plays the video once the soundbar has settled on its PCM.
     *
     * The Dolby widens the HDMI link, but the video's player set its sound output up at stereo
     * before that and keeps it until a pause and play. Measured on the soundbar, all with
     * Continuous Audio Connection off:
     * - The Dolby stopping while the TrueHD played on, then a pause and play by hand some seconds
     *   later: stereo PCM, then multichannel PCM. Twice, on two builds.
     * - A pause and play just as the Dolby stopped: the link was silent for half a second and fell
     *   back to stereo, and no later pause and play brought it back.
     * - A pause and play while the Dolby still played: stereo PCM after the Dolby stopped, and
     *   multichannel PCM after a pause and play by hand.
     * So the Dolby stops while the video plays, and the pause comes `reopenAfterPrimer` later.
     * Hidden from the page.
     */
    private func settleAudio(after delay: TimeInterval) {
        AudioOutput.stopPrimer(after: delay)
        guard primes else { return }
        let generation = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + delay + Self.reopenAfterPrimer) { [weak self] in
            guard let self, generation == self.generation, self.current != nil, !self.ended,
                  !self.paused, !self.reopening, self.engine.state == .playing,
                  let audio = self.activeAudio else { return }
            let decoded = self.engine.audioDelivery == .decoded
                || (self.engine.audioDelivery == .bridged && self.engine.loadedAudioIsLossless)
            var sent = audio.channels
            if let limit = self.shaping.maxChannels { sent = min(sent, limit) }
            guard decoded, sent > 2 else { return }
            // Always, whatever the session reads: it read 32 channels just after the Dolby stopped with
            // the video's sound still downmixed to 2, so its count can't skip this.
            self.reopeningCount += 1
            self.engine.pause()
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.reopenPause) { [weak self] in
                guard let self else { return }
                guard generation == self.generation, self.current != nil, !self.ended else {
                    self.endReopening()
                    return
                }
                // Paused from the page meanwhile: it stays paused, and the page already knows.
                if !self.paused { self.engine.play() }
                AudioOutput.notePrimer("paused and played the video \(Int(Self.reopenAfterPrimer)) s later, "
                    + "\(audio.channels) ch \(audio.codec)")
                // The play's own state change arrives after this call.
                DispatchQueue.main.async { self.endReopening() }
            }
        }
    }

    private func stateChanged(_ state: PlaybackState) {
        guard current != nil, !ended else { return }
        // Loaded paused for the link: buffering to the page, not paused.
        if holdingForLink, case .paused = state { return }
        // `settleAudio`'s own pause and play.
        if reopening {
            switch state {
            case .paused, .playing: return
            default: break
            }
        }
        switch state {
        case .playing:
            listener?.playerState(["paused": false])
        case .paused:
            listener?.playerState(["paused": true])
        case .ended:
            // A catch-up of a programme still on air reads on in its archive rather than ending.
            if readOnInArchive() { return }
            keepLastVideo(ending: "played to the end")
            ended = true
            holdingForLink = false
            landingHold = false
            listener?.playerEnded(reason: "eof", error: nil, cause: nil, status: nil)
            if let next = queued {
                start(next)
            } else {
                // As `stop()` and `failed` leave the page: no spinner or seek left showing, no primer playing on.
                AudioOutput.stopPrimer(after: 0)
                listener?.playerState(["idle": true, "buffering": false, "seeking": false])
            }
        case .error(let message):
            failed(message)
        case .idle, .loading, .seeking:
            break
        }
    }

    /**
     * A catch-up from an Xtream archive whose read ended short of the programme's length: the panel held
     * the programme only up to when it was asked for, as it was still on air, and it has recorded more
     * since. It's asked for again from the start of the minute it got to, and the page, which isn't told
     * it ended, plays on from there, as far behind the channel as before, the last seconds again. Not
     * landing on the second it got to, as a seek does: a panel sends an archive at about real time, so the
     * picture stood still with a spinner for as long as the seconds into that minute, up to a minute.
     * Seen again, nothing is missed, and a press forward passes it. Only after a read
     * of `archiveReadOnSeconds` or more: about as much more has been recorded in that time, so a short one
     * means it has nearly caught the channel up, and it ends as before, where the page goes on to the
     * live channel (patches/web/0123). Within `archiveEndSeconds` of the programme's length, it ended
     * where the programme did, and ends too. Needs no clock: the address's start is in the panel's own
     * time zone, which it doesn't name. Returns whether it read on.
     */
    private func readOnInArchive() -> Bool {
        guard let request = current, !request.live, !request.isTrailer, !engine.isLive, queued == nil,
              let archive = Timeshift(request.url), let began = readBegan else { return false }
        let reached = shownSeconds
        let length = Double(archive.minutes * 60)
        let readFor = ProcessInfo.processInfo.systemUptime - began
        guard reached > 0, reached < length - Self.archiveEndSeconds, readFor >= Self.archiveReadOnSeconds
        else { return false }
        // The minute's start, which the archive's address starts at, so there's nothing to land on.
        let from = (reached / 60).rounded(.down) * 60
        EngineLogBook.note("[player] catch-up: its archive ended at \(Int(reached)) s of \(Int(length)) s after "
            + "\(Int(readFor)) s, still being recorded; asked for again from \(Int(from)) s, its minute's start")
        start(request, sequential: true, at: from, reopen: true)
        return true
    }
    /// When this load asked for its video: a catch-up's archive held what had been recorded by then. Not
    /// `loadBegan`, which the start's timing line clears.
    private var readBegan: TimeInterval?
    /// A read shorter than this ends at the channel's edge, near enough to go on to it live.
    private static let archiveReadOnSeconds: TimeInterval = 120
    /// An end this near the programme's length is the programme's own.
    private static let archiveEndSeconds: Double = 90

    private func positionChanged(_ seconds: Double) {
        if !ended { noteReached() }
        // Held to land, the minute's start isn't shown: the page keeps the place it was asked for. Only a
        // session playing, paused or seeking moves the place: a clock zeroed on the way to an error, before
        // the failure arrives, would otherwise become where a catch-up's retry resumes from.
        switch engine.state {
        case .playing, .paused, .seeking: break
        default: return
        }
        guard current != nil, !ended, !landingHold else { return }
        // A catch-up's archive from a later minute plays from its own zero.
        let offset = timeshiftOffset
        shownSeconds = seconds + offset
        var state: Message = ["positionMs": shownSeconds * 1000]
        let ahead = engine.clock.bufferedPosition
        if ahead != lastBuffered {
            lastBuffered = ahead
            state["buffered"] = ahead > seconds
                ? [["startMs": shownSeconds * 1000, "endMs": (ahead + offset) * 1000]] : []
        }
        listener?.playerState(state)
    }

    // MARK: Reference lines

    /// The file's own subtitle track the page is lining an added one up against, decoded beside the one
    /// shown and never drawn, and the lines already handed over.
    private var watchedTrack: Int?
    private var sentLines = SentLines()
    private var lineWatch: AnyCancellable?

    /**
     * The lines sent to the page's sync, each with the load that decoded it. Within a load a line is the same
     * line only at the same times. Across a catch-up's reopened loads, whose clocks the minute offset only
     * brings near (a panel starts "minute m" at a packet near it, not on it), one starting within
     * `tolerance` with a like length is taken for the same, so the page doesn't get a stretch twice at two
     * offsets. A picture line goes by its start alone.
     */
    private struct SentLines {
        private var buckets: [Int: [(start: Double, end: Double?, load: Int)]] = [:]
        private(set) var count = 0
        /// The load lines are being decoded on now, counted from the watch's first.
        var load = 0
        static let tolerance: Double = 1.5
        static let exact: Double = 0.05
        static let lengthTolerance: Double = 0.25

        /// Records the line; false when it was sent already.
        mutating func insert(start: Double, end: Double?) -> Bool {
            let key = Int(start.rounded(.down))
            for bucket in (key - 2)...(key + 2) {
                for line in buckets[bucket] ?? [] {
                    let sameLoad = line.load == load
                    guard abs(line.start - start) <= (sameLoad ? Self.exact : Self.tolerance) else { continue }
                    switch (end, line.end) {
                    case (nil, nil):
                        return false
                    case let (end?, sentEnd?):
                        if abs((sentEnd - line.start) - (end - start)) <= (sameLoad ? Self.exact : Self.lengthTolerance) {
                            return false
                        }
                    default:
                        continue
                    }
                }
            }
            buckets[key, default: []].append((start, end, load))
            count += 1
            return true
        }
    }
    private var indexWatch: Task<Void, Never>?
    /// The file's subtitle index, read once per file (`SubtitleIndex`); nil inside for a file without one.
    private var fileIndex: (url: String, timelines: Task<[SubtitleIndex.Timeline]?, Never>)?

    /**
     * The page's `player-subtitle-index`: when each of the file's own subtitles' lines show, by the
     * engine's track id, from the file's index; nil without one. The index lists the subtitles in file
     * order, the engine's ids are FFmpeg's stream indexes, also in file order, so the two pair up
     * when they count the same tracks of the same kinds, as the desktop app pairs them with mpv's.
     */
    func subtitleIndex() async -> [Int: [(start: Double, end: Double)]]? {
        // An Xtream catch-up archive is MPEG-TS, which has no index, and reading its head would be a second
        // connection to a panel that may allow only one, breaking the stream playing or refusing its next.
        guard let request = current, Timeshift(request.url) == nil, let url = URL(string: request.url) else { return nil }
        if fileIndex?.url != request.url {
            // The last file's read stops after the request it has under way (`RangeReader.read`).
            fileIndex?.timelines.cancel()
            let headers = request.headers
            fileIndex = (request.url, Task {
                do {
                    let timelines = try await SubtitleIndex.read(url: url, headers: headers)
                    EngineLogBook.note("[sync] the file's index lists \(timelines.count) subtitle tracks: "
                        + timelines.map { "\($0.codec) \($0.lines.count) lines" }.joined(separator: ", "))
                    return timelines
                } catch is CancellationError {
                    return nil
                } catch {
                    EngineLogBook.note("[sync] no index of the file's subtitles: \(error)")
                    return nil
                }
            })
        }
        guard let timelines = await fileIndex?.timelines.value, !timelines.isEmpty,
              current?.url == request.url else { return nil }
        // The engine's tracks come with its read of the file's header, which may still be going on.
        var own = ownSubtitleTracks()
        for _ in 0..<20 where own.isEmpty && current?.url == request.url {
            try? await Task.sleep(nanoseconds: 250_000_000)
            own = ownSubtitleTracks()
        }
        let listed = "index " + timelines.map(\.codec).joined(separator: ", ") + "; player "
            + own.map { "\($0.id) \($0.codec)" }.joined(separator: ", ")
        // Paired by count alone, as the desktop and Android apps pair theirs.
        guard own.count == timelines.count else {
            EngineLogBook.note("[sync] the file's index doesn't pair with the player's subtitles: \(listed)")
            return nil
        }
        // Said, as a pairing the kinds disagree on may be off by a track, though it's used as theirs is.
        if !zip(own, timelines).allSatisfy({ Self.isPictureCodec($0.codec) == $1.isPicture }) {
            EngineLogBook.note("[sync] the file's index pairs with the player's subtitles by count, their kinds differing: \(listed)")
        }
        return Dictionary(uniqueKeysWithValues: zip(own, timelines).map { ($0.id, $1.lines) })
    }

    private func ownSubtitleTracks() -> [TrackInfo] {
        engine.subtitleTracks.filter { !$0.isExternal }.sorted { $0.id < $1.id }
    }

    /**
     * The page's `player-subtitle-lines`: the times of `id`'s lines, for its automatic subtitle sync,
     * which compares them with an added subtitle's. All at once from the file's index where it has
     * one; otherwise, and for a text track also, as the engine decodes the track on its second
     * subtitle channel, so what's on screen is untouched. Nil, or a track that isn't the file's own,
     * stops.
     */
    /// `resumed`: asked again after a reopened load (`restorePicks`), sending only the lines the page hasn't had.
    func watchLines(track id: String?, onLines: @escaping ([Message]) -> Void, resumed: Bool = false) {
        endLineWatch()
        linesAsked = id.map { ($0, onLines) }
        // After a reopened load, the index's lines go only if the earlier watch didn't get to send them.
        var indexAlreadySent = false
        if resumed, let kept = linesKept, kept.id == id {
            sentLines = kept.lines
            // Lines from here are another load's, matched to the kept ones with `SentLines.tolerance`.
            sentLines.load += 1
            indexAlreadySent = kept.indexSent
            indexLinesSent = kept.indexSent
        } else {
            linesKept = nil
        }
        guard let id else { return }
        // Each step in the app menu's log, so a sync that never settles shows where it stopped.
        guard let request = current, !ended else {
            return EngineLogBook.note("[sync] the page asked for track \(id)'s lines with nothing playing")
        }
        guard let index = Int(id),
              let track = engine.subtitleTracks.first(where: { $0.id == index && !$0.isExternal }) else {
            return EngineLogBook.note("[sync] the page asked for track \(id)'s lines, which isn't one of the file's own")
        }
        // Text tracks decode from the session's packet store. A picture track additionally starts the engine's
        // forward subtitle prefetcher, a second source connection a one-connection catch-up panel may refuse.
        guard Timeshift(request.url) == nil || !Self.isPictureCodec(track.codec) else {
            linesAsked = nil
            return EngineLogBook.note("[sync] no second read of catch-up picture subtitle track \(id)")
        }
        watchedTrack = index
        let pictures = Self.isPictureCodec(track.codec)
        /*
         * Every line from the file's index at once where it has one, as AIOStreams' desktop and Android
         * apps send them: the page's match then has the whole file and settles in a moment, a subtitle
         * timed for another frame rate included, whose drift a few minutes of lines hide. A text track's
         * lines then come from the engine's decode as well, for any the index leaves out; a picture
         * track's come from the index alone, as its decoded ends can still change after it shows.
         */
        indexWatch = Task { [weak self] in
            let indexed = await self?.subtitleIndex()?[index]
            guard let self, !Task.isCancelled, self.watchedTrack == index else { return }
            // Any lines the index has, as the desktop and Android apps send them; after a reopened load the
            // page has had them already.
            if let indexed, !indexed.isEmpty {
                if !indexAlreadySent {
                    EngineLogBook.note(String(format: "[sync] %d lines of track %d from the file's index sent to the page, %.1f s to %.1f s",
                                              indexed.count, index, (indexed.first?.start ?? 0) / 1000, (indexed.last?.end ?? 0) / 1000))
                    onLines(indexed.map { line -> Message in ["startMs": line.start, "endMs": line.end] })
                    self.indexLinesSent = true
                }
                if pictures { return }
            }
            EngineLogBook.note("[sync] reading track \(index)'s lines (\(track.codec), \(track.language ?? "no language")) for the page's subtitle sync")
            self.watchDecoded(index: index, pictures: pictures, onLines: onLines)
        }
    }

    /// The lines of the file's own track `index` as the engine's second subtitle channel decodes them.
    /// The lines go to the page on the programme's time: a catch-up's archive asked for from a later minute
    /// starts its own at zero (`timeshiftOffset`), as the index's lines and the page's added subtitles don't.
    private func watchDecoded(index: Int, pictures: Bool, onLines: @escaping ([Message]) -> Void) {
        engine.selectSecondarySubtitleTrack(index: index)
        let offset = timeshiftOffset
        var reported = 0
        var long = 0
        var skipped = 0
        var lastPlayhead: Double?
        /*
         * A picture subtitle (PGS, DVD, DVB) has no end of its own. The engine publishes each with an
         * open placeholder end (49.7 days) and closes it later from the next packet on its stream, and
         * that end can still shorten after a later picture shows: the engine withholds an end it can't
         * vouch for yet, takes an upper bound across a stretch it hasn't read, and leaves a second
         * picture of the same display set open. The page keeps the first end it gets for a line and
         * drops any longer than 12 s, so taking each picture as soon as a later one came lost those
         * lines or stretched them into the gap after, and the match never came out sure of itself.
         * A picture goes once the playhead has passed its end, as the engine has read past it by
         * then, one line for all the pictures of a display set. A text line's end is its own from
         * the first.
         */
        lineWatch = engine.$secondarySubtitleCues
            .combineLatest(engine.clock.$sourceTime)
            .sink { [weak self] cues, playhead in
                guard let self, self.watchedTrack == index else { return }
                // A jump: pictures behind the new position may be closed at the landing rather than
                // their own end, so the ones not sent yet stay out.
                let jumped = lastPlayhead.map { abs(playhead - $0) > Self.lineJumpSeconds } ?? false
                lastPlayhead = playhead
                var lines: [(start: Double, end: Double)] = []
                if pictures {
                    // A display set's pictures share its start; the line ends with the last of them.
                    var ends: [Double: Double] = [:]
                    for cue in cues where cue.endTime > cue.startTime {
                        let open = cue.endTime - cue.startTime >= Self.openEndedSeconds
                        ends[cue.startTime] = max(ends[cue.startTime] ?? 0, open ? .infinity : cue.endTime)
                    }
                    for (start, end) in ends where start < playhead {
                        if jumped {
                            if self.sentLines.insert(start: start + offset, end: nil) { skipped += 1 }
                            continue
                        }
                        guard end <= playhead, self.sentLines.insert(start: start + offset, end: nil) else { continue }
                        lines.append((start + offset, end + offset))
                    }
                } else {
                    for cue in cues where cue.endTime > cue.startTime
                        && cue.endTime - cue.startTime < Self.openEndedSeconds {
                        // Cues come again as the decoded window moves; each line goes once.
                        let start = cue.startTime + offset, end = cue.endTime + offset
                        guard self.sentLines.insert(start: start, end: end) else { continue }
                        lines.append((start, end))
                    }
                }
                guard !lines.isEmpty else { return }
                long += lines.filter { $0.end - $0.start > Self.longestLineSeconds }.count
                // The first lines, then at 30 and 60, where the page tries a match (30 lines over a minute, 60 to
                // stand alone), then every hundred.
                let count = self.sentLines.count - skipped
                if reported == 0 || (reported < 30 && count >= 30) || (reported < 60 && count >= 60)
                    || count / 100 > reported / 100 {
                    reported = count
                    EngineLogBook.note(String(format: "[sync] %d lines of track %d sent to the page, from %.1f s to %.1f s (playing at %.1f s); %d longer than 12 s, %d left out at jumps",
                                              reported, index, lines.map(\.start).min() ?? 0, lines.map(\.end).max() ?? 0,
                                              playhead, long, skipped))
                }
                onLines(lines.sorted { $0.start < $1.start }.map { line -> Message in
                    ["startMs": line.start * 1000, "endMs": line.end * 1000]
                })
            }
    }

    /// The engine's open end for a line whose end hasn't come, an hour being past any authored one.
    private static let openEndedSeconds: Double = 3600
    /// The page's longest line; longer ones it takes for signs or songs and leaves out of the match.
    private static let longestLineSeconds: Double = 12
    /// A playhead move between two of the clock's ticks that only a seek makes.
    private static let lineJumpSeconds: Double = 3

    private func endLineWatch() {
        indexWatch?.cancel()
        indexWatch = nil
        lineWatch = nil
        sentLines = SentLines()
        indexLinesSent = false
        guard watchedTrack != nil else { return }
        watchedTrack = nil
        engine.clearSecondarySubtitle()
    }

    private func reportTracks() {
        // A reopened load's list goes once its added subtitles are back (`restorePicks`).
        guard current != nil, !restoringPicks else { return }
        let tracks = engine.audioTracks.map { track($0, type: "audio") }
            + engine.subtitleTracks.map { track($0, type: "subtitle") }
        listener?.playerTracks(tracks)
    }

    private func track(_ track: TrackInfo, type: String) -> Message {
        var entry: Message = [
            "id": String(track.id),
            "type": type,
            "default": track.isDefault,
            "forced": track.isForced,
            "hearingImpaired": track.isHearingImpaired,
            "visualImpaired": track.isVisualImpaired,
            "external": track.isExternal,
        ]
        // An added file's title as the page named it: the page finds the file's text and its retimed copy by it.
        var title = track.isExternal ? track.name : track.name.trimmingCharacters(in: .whitespaces)
        // The page tells commentary from the title alone, so a file's commentary flag says so there, or the
        // page took the track for the main one and could pick it by default.
        if track.isCommentary, !title.localizedCaseInsensitiveContains("commentary") {
            title = title.isEmpty ? "Commentary" : "\(title) · Commentary"
        }
        if type == "audio" {
            // So the track list says which one carries Atmos, as the file's own names often don't.
            let profile = track.profile ?? ""
            let atmos = track.isAtmos || profile.localizedCaseInsensitiveContains("atmos")
            let dtsx = track.isDTSX || profile.localizedCaseInsensitiveContains("DTS:X")
            if atmos, !title.localizedCaseInsensitiveContains("atmos") {
                title = title.isEmpty ? "Dolby Atmos" : "\(title) · Dolby Atmos"
            } else if dtsx, !title.localizedCaseInsensitiveContains("DTS:X") {
                title = title.isEmpty ? "DTS:X" : "\(title) · DTS:X"
            }
        }
        if !title.isEmpty { entry["title"] = title }
        // No language rather than ISO 639's "none" codes, as the Android app leaves them out: the page takes two
        // "und" tracks for the same language, and one without a language for no language.
        if let language = track.language, !language.isEmpty,
           !Self.noLanguages.contains(language.lowercased()) { entry["language"] = language }
        if !track.codec.isEmpty { entry["codec"] = Self.pageCodec(track.codec) }
        if type == "subtitle", let added = addedTracks.first(where: { $0.engineID == track.id }) {
            entry["id"] = String(added.pageID)
            if let url = added.pageURL { entry["url"] = url }
        }
        return entry
    }

    /**
     * A codec as the page names it: FFmpeg's codec descriptor names, as the desktop and Android apps report
     * them. The engine's `TrackInfo.codec` is libavcodec's decoder name, which for most text subtitles is the
     * same but not for SubRip or the picture ones, so the page took a PGS track (`pgssub`) or an SRT one
     * (`srt`, Matroska's S_TEXT/UTF8) for no subtitle it could match an added one against, and its automatic
     * subtitle sync never started: on a Blu-ray remux, and on any file whose own subtitles are SRT.
     */
    static func pageCodec(_ codec: String) -> String {
        switch codec.lowercased() {
        case "srt": return "subrip"
        case "pgssub": return "hdmv_pgs_subtitle"
        case "dvdsub": return "dvd_subtitle"
        case "dvbsub": return "dvb_subtitle"
        case "libzvbi_teletextdec": return "dvb_teletext"
        // Audio the same way, as the Android app names them: DTS of every kind is "dts" there.
        case "dca": return "dts"
        case "mp3float": return "mp3"
        case "mp2float": return "mp2"
        case "mp1float": return "mp1"
        // Video too: AV1 decoded through dav1d.
        case "libdav1d": return "av1"
        default: return codec
        }
    }

    /// A picture subtitle, by the engine's decoder name or FFmpeg's descriptor name.
    static func isPictureCodec(_ codec: String) -> Bool {
        ["pgssub", "dvdsub", "dvbsub", "hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle"].contains(codec.lowercased())
    }

    /// ISO 639 codes for no language: undetermined, no linguistic content, uncoded, multiple; and the
    /// words `unknown` and `undetermined`, which the page also takes for none and some muxers write out.
    private static let noLanguages: Set<String> = ["und", "zxx", "mis", "mul", "unknown", "undetermined"]

    /// The track names no language, by none given or one of `noLanguages`.
    private static func hasNoLanguage(_ track: TrackInfo) -> Bool {
        guard let language = track.language?.trimmingCharacters(in: .whitespaces).lowercased(), !language.isEmpty else {
            return true
        }
        return noLanguages.contains(language)
    }

    private func reportChapters() {
        guard current != nil else { return }
        let chapters: [Message] = engine.mediaChapters.map { chapter in
            var entry: Message = ["startMs": chapter.startSeconds * 1000]
            if !chapter.name.isEmpty { entry["title"] = chapter.name }
            return entry
        }
        listener?.playerChapters(chapters)
    }

    /// The audio track playing, if any.
    var activeAudio: TrackInfo? {
        engine.audioTracks.first { $0.id == engine.activeAudioTrackIndex }
    }

    /// The receiver gets the Dolby bitstream itself: what the page shows as passthrough.
    var bitstreaming: Bool {
        engine.audioDelivery == .streamCopy && ["ac3", "eac3"].contains(activeAudio?.codec ?? "")
    }

    private func reportPassthrough() {
        guard current != nil, !ended else { return }
        listener?.playerState(["passthrough": bitstreaming])
    }

    // MARK: The picture

    /// Where the picture is drawn, in the video view's coordinates, which the overlay shares.
    private func videoRect() -> CGRect {
        let bounds = view.bounds
        if engine.videoRoute != .software, let layer = engine.nativePlayerLayer {
            let rect = layer.videoRect
            if rect.width > 0, rect.height > 0 { return rect }
        }
        var size = engine.softwareDisplaySize ?? .zero
        if size.width <= 0 || size.height <= 0 {
            size = CGSize(width: Double(engine.sourceVideoWidth) * engine.sourceVideoPixelAspectRatio,
                          height: Double(engine.sourceVideoHeight))
        }
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        switch engine.videoGravity {
        case .resize:
            return bounds
        case .resizeAspectFill:
            let scale = max(bounds.width / size.width, bounds.height / size.height)
            let fitted = CGSize(width: size.width * scale, height: size.height * scale)
            return CGRect(x: bounds.midX - fitted.width / 2, y: bounds.midY - fitted.height / 2, width: fitted.width, height: fitted.height)
        default:
            let scale = min(bounds.width / size.width, bounds.height / size.height)
            let fitted = CGSize(width: size.width * scale, height: size.height * scale)
            return CGRect(x: bounds.midX - fitted.width / 2, y: bounds.midY - fitted.height / 2, width: fitted.width, height: fitted.height)
        }
    }

    // MARK: Picture in picture

    /// The background began with the picture-in-picture window showing, and it hasn't closed out there.
    private var heldByWindow = false

    /**
     * The window shows or has gone (`PictureInPicture`). The engine keeps the
     * session through the background while it shows, and AVPlayer draws the
     * text subtitles in it from the engine's native rendition.
     */
    func setPictureInPicture(_ on: Bool) {
        engine.pictureInPictureActive = on
        // Off at once; on only once the window shows (`showSubtitlesInWindow`), as picking the
        // rendition makes AVPlayer fetch it, which held up the window's start.
        if !on { engine.setNativeSubtitleRendering(false) }
        // Closed out in the background: the engine lets the video go, so it's opened again on the way back.
        if !on, UIApplication.shared.applicationState == .background { heldByWindow = false }
    }

    /// The window shows: AVPlayer draws the text subtitles in it from the engine's native rendition.
    func showSubtitlesInWindow() {
        guard engine.pictureInPictureActive else { return }
        engine.setNativeSubtitleRendering(true)
    }

    // MARK: Background

    /**
     * tvOS gives the decoder back when the app leaves the screen. A video the app paused on leaving keeps
     * its session (`retainsVideoPipelineWhenBackgrounded`) and comes back as it was; one the engine let go
     * all the same (`needsForegroundVideoRestore`) is opened again here, paused where it was. Without the
     * retention the engine let every video go, as it could otherwise wedge tvOS's media server across a
     * long suspension.
     */
    private func enteredBackground() {
        leftWithFile = current != nil && !ended
        heldByWindow = engine.pictureInPictureActive
    }

    private func becameActive() {
        // A catch-up's retry that came due in the background (`failed`), made now.
        if let retry = retryOnReturn {
            retryOnReturn = nil
            // This return is handled: the next becoming active without leaving the screen (Control Center
            // closing) mustn't take it for a return from the background, playing a paused video.
            leftWithFile = false
            heldByWindow = false
            if current?.url == retry.request.url, ended {
                EngineLogBook.note("[player] back from the background: the catch-up's retry from \(Int(retry.seconds)) s")
                start(retry.request, sequential: true, at: retry.seconds, reopen: true)
            }
            return
        }
        guard leftWithFile else { return }
        leftWithFile = false
        // The picture-in-picture window kept the session running the whole time.
        if heldByWindow {
            heldByWindow = false
            return
        }
        guard let current, !ended else { return }
        // The engine that served it stopped as the app left (`EngineStreams`); the page opens it again
        // from a new one, so reading the old address would only fail.
        if EngineStreams.shared.isGone(current.url) {
            EngineLogBook.note("[player] back from the background: the engine's stream is gone; the page opens it again")
            return
        }
        let generation = generation
        Task { [weak self] in
            await withCheckedContinuation { done in AudioOutput.activate { done.resume() } }
            // A video that ended or failed meanwhile doesn't change the generation (`stateChanged`, `failed`).
            guard let self, generation == self.generation, !self.ended else { return }
            // The link has likely gone back to stereo while the app was away.
            if self.primes { AudioOutput.startPrimer() }
            // The paused session came through the background whole: nothing to open again.
            if !self.engine.needsForegroundVideoRestore {
                EngineLogBook.note("[player] back from the background: the paused video kept its session")
                if !self.paused { self.engine.play() }
                self.settleAudio(after: 3)
                return
            }
            // A catch-up read straight through can't be reloaded where it is: its archive again from here.
            if self.catchUpReadsStraight, let request = self.current {
                EngineLogBook.note("[player] back from the background: the catch-up's archive again from \(Int(self.shownSeconds)) s")
                self.start(request, sequential: true, at: self.shownSeconds, reopen: true)
                return
            }
            do {
                // It keeps the options and the transport, so a paused video comes back paused.
                try await self.engine.reloadAtCurrentPosition()
                guard generation == self.generation, !self.ended else { return }
                if self.paused { self.engine.pause() } else { self.engine.play() }
                self.settleAudio(after: 3)
            } catch is CancellationError {
            } catch {
                guard generation == self.generation else { return }
                self.failed(error.localizedDescription)
            }
        }
    }

    // MARK: Statistics

    /**
     * The numbers the page's statistics show, in the shape the Android app's
     * ExoPlayer sends them: the page then writes the readout, Atmos
     * passthrough included. `cpuMs` and `atMs` give it the app's CPU use.
     */
    func stats() -> Message {
        // The page's readout names the engine from this, where it writes ExoPlayer otherwise (patches/web/0009).
        var stats: Message = ["engine": "AetherEngine \(Self.version)"]
        if let codec = engine.sourceVideoCodecName {
            stats["videoMime"] = Self.videoMimes[codec] ?? "video/\(codec)"
            stats["width"] = Int(engine.sourceVideoWidth)
            stats["height"] = Int(engine.sourceVideoHeight)
            if let fps = engine.sourceVideoFrameRate { stats["frameRate"] = fps }
            if engine.sourceVideoBitrate > 0 { stats["videoBitrate"] = engine.sourceVideoBitrate }
            switch engine.sourceVideoFormat {
            case .hdr10, .hdr10Plus, .dolbyVision:
                stats["colorTransfer"] = 6
                stats["colorSpace"] = 6
            case .hlg:
                stats["colorTransfer"] = 7
                stats["colorSpace"] = 6
            case .sdr:
                break
            }
            if let decoder = engine.activeVideoDecoder { stats["videoDecoder"] = decoder }
            var route = "\(Self.routeName(engine.videoRoute)), \(Self.formatName(engine.videoFormat))"
            if let profile = engine.sourceDVProfile { route = "Dolby Vision profile \(profile) as " + route }
            stats["dolbyVisionRoute"] = route
        }
        // The page's Upscaling line, as the Android app sends it.
        if let summary = upscalingSummary { stats["upscaling"] = summary }
        // What the TV can show, as Android lists its display's HDR types. tvOS reports no HDR10+ capability,
        // so HDR10+ is listed while it's the mode playing. Dolby Vision profiles are the Apple TV's decoder's:
        // every Apple TV 4K decodes profiles 5 and 8 itself, whatever the TV.
        let display = AetherEngine.displayCapabilities
        var hdrTypes: [Int] = []
        if display.supportsDolbyVision { hdrTypes.append(1) }
        if display.supportsHDR10 { hdrTypes.append(2) }
        if display.supportsHLG { hdrTypes.append(3) }
        if let playing = Self.hdrType(engine.videoFormat), !hdrTypes.contains(playing) { hdrTypes.append(playing) }
        stats["hdrTypes"] = hdrTypes.sorted()
        stats["dolbyVisionProfiles"] = [5, 8]
        if let audio = activeAudio {
            stats["audioMime"] = Self.audioMime(audio)
            stats["channels"] = audio.channels
            if audio.sampleRate > 0 { stats["sampleRate"] = audio.sampleRate }
            if audio.bitrate > 0 { stats["audioBitrate"] = audio.bitrate }
            let object = engine.liveTelemetry?.objectAudio
            var decoder = engine.activeAudioDecoder ?? Self.deliveryName(engine.audioDelivery)
            if let object {
                decoder += " · \(object.layout.rawValue) bed, \(object.activeObjects) of \(object.objects) objects"
                    + (object.heightChannels > 0 ? ", \(object.heightChannels) height channels" : "")
            }
            stats["audioDecoder"] = decoder
            if bitstreaming {
                stats["outputMime"] = Self.audioMime(audio)
                stats["outputChannels"] = audio.channels
            } else if let object {
                stats["outputMime"] = "audio/raw"
                stats["outputChannels"] = object.layout.speakers.count
            } else if engine.audioDelivery == .decoded || (engine.audioDelivery == .bridged && engine.loadedAudioIsLossless) {
                stats["outputMime"] = "audio/raw"
                // The channels sent: the track's, less any the page's channel setting folds away. The audio
                // session's channel counts say nothing about the sound over HDMI: 2 of 32 with Continuous Audio
                // Connection on or off, while a TrueHD 7.1 channel check plays every speaker.
                var sent = audio.channels
                if let limit = shaping.maxChannels { sent = min(sent, limit) }
                stats["outputChannels"] = max(1, sent)
            }
        }
        if let telemetry = engine.liveTelemetry {
            if let ahead = telemetry.forwardBufferSeconds { stats["bufferedMs"] = ahead * 1000 }
            if let dropped = telemetry.droppedFrameCount {
                stats["droppedFrames"] = dropped
                // AVPlayer counts the frames it drops, not those it shows: the shown are estimated from the
                // time played at the file's frame rate, less the dropped, for the page's Frames line.
                // Finite too: a rate with a zero denominator is infinite, and its frame count can't be an Int.
                if let fps = engine.sourceVideoFrameRate, fps > 0, fps.isFinite, health.playedSeconds > 0 {
                    stats["renderedFrames"] = max(0, Int((health.playedSeconds * fps).rounded()) - dropped)
                }
            }
        }
        return ["type": "player-stats", "stats": stats, "cpuMs": Self.cpuMs, "atMs": Date().timeIntervalSince1970 * 1000]
    }

    /// The title the page shows for the video, from its Now Playing item, to name it in the last video's report.
    var title: String?

    /// The report of the last video, as it stood when it stopped, ended or failed, until the app quits.
    private(set) var lastVideo: [String]?

    private func keepLastVideo(ending: String) {
        guard let request = current else { return }
        let file = URL(string: request.url).map { $0.lastPathComponent.removingPercentEncoding ?? $0.lastPathComponent }
        let name = title ?? file ?? "?"
        let time = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        let position = engine.clock.currentTime
        let at = position > 0 ? String(format: " at %d:%02d:%02d", Int(position) / 3600, Int(position) / 60 % 60, Int(position) % 60) : ""
        lastVideo = ["Last video: \(name), \(ending)\(at), \(time)"] + videoReport
    }

    /**
     * What the upscaling stage did for the video, for the page's Upscaling line and the report; nil when it
     * wasn't asked for. The stages that ran are spelled out. Since engine 7.82 (AE#1229) the automatic route
     * is VideoToolbox super resolution then Lanczos-3 for SD, and Lanczos-3 alone above SD; there is no
     * MetalFX. When super resolution keeps overrunning its frame budget or failing, the engine drops it and
     * carries on with Lanczos-3 alone to the same target (`degraded`, `scaler` `.lanczos`, `mlScale` nil).
     */
    private var upscalingSummary: String? {
        guard let upscale = engine.activeUpscale else {
            return loadedUpscaling || loadedFullHD
                ? "not used for this video (the engine's [Upscale] line says why)" : nil
        }
        let from = "\(Int(upscale.sourceSize.width))x\(Int(upscale.sourceSize.height))"
        let to = "\(Int(upscale.targetSize.width))x\(Int(upscale.targetSize.height))"
        if upscale.scaler == .lanczos {
            // The page's Upscale 1080p video, 720p and the rest above SD on the automatic route, and SD where
            // the device has no super resolution (an A12 Apple TV) or the stage dropped it. One pass along the
            // rows and one down the columns, six taps each; nothing sits below it, so a stage that overruns
            // its frame budget switches off.
            var line = "\(from) to \(to): " + (upscale.ewaLanczos != nil ? "EWA Lanczos" : "Lanczos-3")
            if upscale.degraded && upscale.ewaLanczos == nil && !loadedLineArt {
                line += " (super resolution dropped: it ran over its frame budget or kept failing)"
            }
            if let reason = upscale.disabledReason { line = "off (\(reason)), was \(line)" }
            return line
        }
        if upscale.scaler == .lineArt {
            // Anime4K's own networks, 2x, then a resample to the target where 2x doesn't land on it. When
            // it overruns the frame budget the engine drops its restore pass first, then falls back to
            // the automatic route or switches off.
            var line = "\(from) to \(to): Anime4K line art 2x"
            if let reason = upscale.disabledReason { line = "off (\(reason)), was \(line)" }
            return line
        }
        // The automatic route on SD: super resolution, then Lanczos-3 to fit the display, which the engine
        // leaves out where super resolution lands on the target itself.
        var stages: [String] = []
        if let ml = upscale.mlScale { stages.append(String(format: "super resolution %.0fx", ml)) }
        let reached = upscale.mlScale.map { ml in
            Int((Float(upscale.sourceSize.width) * ml).rounded(.down)) & ~1 == Int(upscale.targetSize.width)
                && Int((Float(upscale.sourceSize.height) * ml).rounded(.down)) & ~1 == Int(upscale.targetSize.height)
        } ?? false
        if !reached { stages.append("Lanczos-3") }
        var line = "\(from) to \(to): " + stages.joined(separator: " then ")
        if let reason = upscale.disabledReason { line = "off (\(reason)), was \(line)" }
        return line
    }

    /// What the app menu and the diagnostics say about the video and its sound.
    var report: [String] {
        guard current != nil, !ended else {
            var lines = ["Player: AetherEngine \(Self.version), nothing playing", "Audio output: \(AudioOutput.routeSummary)"]
            if let lastVideo { lines += [""] + lastVideo }
            return lines
        }
        return videoReport
    }

    /// The video's own lines, while it's loaded.
    private var videoReport: [String] {
        var lines = [
            "Player: AetherEngine \(Self.version), \(Self.routeName(engine.videoRoute))",
            "Video: \(engine.sourceVideoCodecName ?? "?") \(engine.sourceVideoWidth)×\(engine.sourceVideoHeight)"
                + (engine.sourceVideoFrameRate.map { String(format: " %.3f fps", $0) } ?? "")
                + ", \(Self.formatName(engine.sourceVideoFormat))"
                + (engine.sourceDVProfile.map { " (profile \($0))" } ?? "")
                + " → shown as \(Self.formatName(engine.videoFormat))",
            "Video decoder: \(engine.activeVideoDecoder ?? "none")",
        ]
        if let upscaling = upscalingSummary { lines.append("Upscaling: \(upscaling)") }
        if let audio = activeAudio {
            lines.append("Audio track: \(audio.codec) \(audio.channels) ch"
                + (audio.profile.map { ", \($0)" } ?? "")
                + (audio.isAtmos ? ", Atmos (JOC) confirmed" : ""))
        } else {
            lines.append("Audio track: none")
        }
        lines.append("Audio delivery: \(Self.deliveryName(engine.audioDelivery)); \(engine.activeAudioDecoder ?? "no decoder")")
        if let object = engine.liveTelemetry?.objectAudio {
            lines.append("Object audio: \(object.layout.rawValue) bed, \(object.activeObjects) of \(object.objects) objects active, "
                + "\(object.elevatedObjects) overhead, \(object.heightChannels) height channels")
        }
        lines.append("Audio shaping: \(engine.audioShapingState.rawValue)")
        lines.append("Audio output: \(AudioOutput.routeSummary)")
        if !AudioOutput.primerEnabled {
            lines.append("Dolby primer: off (app menu)")
        } else if let prime = AudioOutput.lastPrime {
            lines.append("Dolby primer: \(prime)")
        }
        if !AudioOutput.routeIsHDMI { lines.append("Atmos needs the HDMI output; this route can't carry Dolby MAT") }
        var connection = "Source connection: " + (openedHeld ? "held (one connection)" : "ranged requests")
        if openedHeld != Self.heldSourceConnection { connection += "; the next video opens with the other" }
        lines.append(connection)
        if EngineLogBook.producerSlow(since: health.startedAt) {
            let objects = engine.liveTelemetry?.objectAudio != nil
            lines.append("Segment producer: below real time at its lower priority this video, so the engine keeps it at "
                + "the higher one (AE#850); a session this heavy may only just keep up, and the buffer grows slowly"
                + (objects ? ". Object audio is the likely weight: turning it off drops the object render, and the APAC "
                    + "encode where the engine uses one rather than PCM" : ""))
        }
        lines += health.lines
        return lines
    }

    private static let videoMimes = [
        "hevc": "video/hevc", "h264": "video/avc", "av1": "video/av01", "vp9": "video/x-vnd.on2.vp9",
        "vp8": "video/x-vnd.on2.vp8", "mpeg2video": "video/mpeg2", "vc1": "video/wvc1",
    ]

    /// The mode the TV shows the video in, as Android's display HDR types, which the page names.
    private static func hdrType(_ format: VideoFormat) -> Int? {
        switch format {
        case .dolbyVision: return 1
        case .hdr10: return 2
        case .hlg: return 3
        case .hdr10Plus: return 4
        case .sdr: return nil
        }
    }

    private static func audioMime(_ track: TrackInfo) -> String {
        let profile = track.profile ?? ""
        switch track.codec {
        case "eac3": return track.isAtmos ? "audio/eac3-joc" : "audio/eac3"
        case "ac3": return "audio/ac3"
        case "truehd", "mlp": return "audio/true-hd"
        // The engine names DTS by libavcodec's decoder, "dca" ("dca 2 ch, DTS-HD MA" in the app menu).
        case "dts", "dca":
            if track.isDTSX || profile.contains("DTS:X") { return "audio/vnd.dts.uhd;profile=p2" }
            return profile.contains("HD") ? "audio/vnd.dts.hd" : "audio/vnd.dts"
        case "aac": return "audio/mp4a-latm"
        case "flac": return "audio/flac"
        case "opus": return "audio/opus"
        case "ac4": return "audio/ac4"
        // The engine names MPEG audio by libavcodec's float decoders; Android's MIME types, as ExoPlayer gives them.
        case "mp3", "mp3float": return "audio/mpeg"
        case "mp2", "mp2float": return "audio/mpeg-L2"
        case "mp1", "mp1float": return "audio/mpeg-L1"
        default: return track.codec.hasPrefix("pcm") ? "audio/raw" : "audio/\(track.codec)"
        }
    }

    static func routeName(_ route: VideoRoute) -> String {
        switch route {
        case .remoteBypass: return "AVPlayer on the stream's own HLS"
        case .loopback: return "AVPlayer (FFmpeg remux)"
        case .software: return "software decode"
        case .audio: return "audio only"
        case .none: return "no route"
        }
    }

    static func formatName(_ format: VideoFormat) -> String {
        switch format {
        case .sdr: return "SDR"
        case .hdr10: return "HDR10"
        case .hdr10Plus: return "HDR10+"
        case .dolbyVision: return "Dolby Vision"
        case .hlg: return "HLG"
        }
    }

    static func deliveryName(_ delivery: AudioDelivery) -> String {
        switch delivery {
        case .streamCopy: return "bitstream, copied untouched"
        case .bridged: return "re-encoded by the audio bridge"
        case .decoded: return "decoded to PCM"
        case .playerManaged: return "AVPlayer's own"
        case .noAudioInSource: return "the file has no sound"
        case .droppedNoPipeline: return "dropped: no way to play this track"
        case .none: return "none"
        }
    }

    /// The app's CPU time, user and system.
    private static var cpuMs: Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        func ms(_ time: timeval) -> Double { Double(time.tv_sec) * 1000 + Double(time.tv_usec) / 1000 }
        return ms(usage.ru_utime) + ms(usage.ru_stime)
    }
}

private extension AetherEngine {
    /// The audio bridge delivers FLAC or 24-bit PCM ("→ FLAC bridge", "→ PCM bridge"), which reach the
    /// receiver as PCM.
    var loadedAudioIsLossless: Bool {
        guard let pipeline = activeAudioDecoder else { return false }
        return pipeline.localizedCaseInsensitiveContains("flac") || pipeline.localizedCaseInsensitiveContains("PCM bridge")
    }
}
