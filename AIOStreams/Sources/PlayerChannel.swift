import AetherEngineFeatures
import AVFoundation
import Combine
import UIKit

/// Carries the page's `player-*` and `now-playing` messages to AetherEngine and the engine's
/// reports back, in the shapes the desktop app's `core/src/playback.rs` reads and writes.
@MainActor
final class PlayerChannel {
    let engine: AetherEngine
    private let send: ([String: Any]) -> Void
    private let overlay: SubtitleOverlayView
    private let thumbnails: ThumbnailStore
    private let nowPlaying: NowPlaying
    /// Shows the video beneath the page, or hides it once nothing plays.
    var showVideo: (Bool) -> Void = { _ in }
    /// A title loaded or stopped, which changes whether Picture in Picture can be offered.
    /// The page's player asks for the stats over the video, or for them to go.
    var statsOverlay: (Bool) -> Void = { _ in }
    var mediaChanged: () -> Void = {}

    /// A title is loaded and hasn't ended.
    var hasMedia: Bool { loadedURL != nil && !ended }
    /// The style the page chose, which the Picture in Picture window's captions follow.
    var subtitleLook: SubtitleLook { overlay.look }

    /// The page's Picture in Picture switch for leaving the app: whether the window opens by itself.
    var leavingChanged: (_ pictureInPicture: Bool) -> Void = { _ in }
    /// Whether the Picture in Picture window has the video, or is taking it.
    var inPictureInPicture: () -> Bool = { false }
    /// The page's Play in the background: the sound goes on with the app away or the screen off.
    private var playsInBackground = false

    /// The window's own close button pauses, as other apps' do.
    func pauseFromPictureInPicture() { change(["paused": true]) }

    private var bag = Set<AnyCancellable>()
    private var loadTask: Task<Void, Never>?
    private var generation = 0
    /// The url the page asked for, exactly as it sent it, which its thumbnails name.
    private var loadedURL: String?
    /// The headers the title loaded with, which reading its subtitle index needs too.
    private var loadedHeaders: [String: String] = [:]
    /// The page's last load, which a source that fabricates byte ranges is loaded again from.
    private var lastLoad: [String: Any]?
    /// A catch-up archive read straight through, and how far into the programme the session
    /// playing it starts: the page's positions are the programme's, the engine's from that start.
    private var archive: CatchUpArchive?
    private var archiveOffset: Double = 0
    /// Seek bar pictures past what the session holds, from a reader of their own on the same
    /// source, as the official apps make theirs over a second connection. Not for live or a
    /// catch-up archive, which can't be read from anywhere but their start.
    private var frames: FrameExtractor?
    private var framesAllowed = false
    /// The web app's Sound settings: the channel cap, dialogue boost, night mode and binaural.
    private var shaping = AudioShaping()
    /// The page's Dolby Vision switch: off plays a Dolby Vision video as its HDR10 / HLG base layer.
    private var dolbyVision = true
    /// The page's Dolby Vision profile 7 FEL switch, sent only as on with Dolby Vision on too. Off until the
    /// page says, as its own default is.
    private var dolbyVisionFel = false
    /// The page's TrueHD Atmos and DTS:X heights switch.
    private var objectAudio = true
    /// The page's Hardware decoding switch: off decodes on the engine's software player.
    private var hardwareDecoding = true
    /// The page's Live TV rewind: how far back a live channel is kept, in minutes, read at the next live
    /// load; 0 keeps none. A half hour until the page says, as its own default is.
    private var liveRewindMinutes: Double = 30
    /// The live channel playing was loaded with a rewind window (`liveRewindMinutes` wasn't 0).
    private var rewindsLive = false
    /// A live channel's rewind window, in whole seconds, as the page was last told (`liveRangeChanged`).
    private var lastLiveRange: (start: Int, end: Int)?
    /// Asked for a live channel's rewind history: more than any iPhone or iPad holds, so only the engine's
    /// quarter of the free space bounds it, as on the Apple TV. 1 TiB rather than Int.max, so nothing the
    /// engine adds to it can overflow.
    private static let liveRewindByteBudget = 1 << 40
    private var indexTask: Task<[SubtitleIndex.Timeline]?, Never>?
    private var lineWatch: Task<Void, Never>?
    private var wantsPaused = false
    private var volume: Double = 1
    private var muted = false
    private var speed: Double = 1
    private var ended = false
    private var restarted = false
    private var lastStatus: Int?
    private var subtitleFiles = 0
    /// The languages a stream's own AVPlayer subtitles are picked from, once, as they arrive.
    private var nativePickLanguages: [String] = []
    /// The user's subtitle types, best first (normal, sdh, forced, signs).
    private var nativePickTypes: [String] = []
    private var nativePicked = false
    /// AVPlayer's own subtitle lines, read for the overlay.
    private lazy var captions = NativeCaptions { [weak self] cues in
        guard let self, self.engine.videoRoute == .remoteBypass else { return }
        self.overlay.setCues(cues)
    }
    private var thumbnailBusy = false
    private var wantedThumbnail: (url: String, positionMs: Double)?
    private var thumbnailCount = 0

    // MARK: The video going on across loads

    /// The address the page asked for, which its thumbnails name. A catch-up reads other addresses of the
    /// same programme as it's asked for again from later minutes (`loadedURL`).
    private var pageURL: String?
    /**
     * Subtitles the page added, in order: added again after a reopened load, as the engine forgets them with
     * each load. `pageID` is the id the page knows the track by, which stays; `engineID` is the engine's for
     * it now, which a reopened load can change, the engine numbering them afresh. As on the Apple TV.
     */
    private struct AddedSubtitle {
        let pageID: Int
        var engineID: Int
        let track: ExternalSubtitleTrack
        /// The address the page named it by, for a server's subtitle; none for a file the user added.
        let url: String?
    }
    private var addedSubtitles: [AddedSubtitle] = []
    /// The id the next added subtitle is known to the page by: the engine's own, until a reopened load.
    private var nextAddedPageID = AetherEngine.externalSubtitleTrackIDBase
    /// The page's own audio pick, by the engine's id for it (its stream's index), put back after a reopened load,
    /// and its language, for where the index isn't there.
    private var pageAudio: Int?
    private var pageAudioLanguage: String?
    private enum SubtitlePick { case off, track(Int) }
    /// The page's own subtitle pick, in its ids; nil while it hasn't picked one.
    private var pageSubtitle: SubtitlePick?
    /**
     * The load under way picks up the same video at another place: a catch-up asked for again from another
     * minute of its archive, for a seek outside what its read holds, after its stream broke off, or as the
     * app comes back. The page sees the video go on, not a new one: no `loaded` again, and its picks and
     * added subtitles stay, put back on the new load (`restorePicks`).
     */
    private var reopenedLoad = false
    /// The page has heard `loaded` for this video, so a reopened load doesn't send it again.
    private var pageHeardLoaded = false
    /// The reopened load hasn't put the page's picks back yet: the engine's reports of its tracks and picks,
    /// which start empty with the load, don't reach the page meanwhile.
    private var restoringPicks = false
    /// The load under way has loaded.
    private var loadedThisLoad = false
    /// Where in the programme the page sees the video: held while a reopened load opens and lands.
    private var shownSeconds: Double = 0
    /// Where in the address now playing the load lands once its read holds it (`land(within:)`).
    private var landWithin: Double?
    /**
     * A catch-up asked for from the minute a place falls in waits paused, the page seeing buffering, until it
     * has landed on that place, rather than playing the minute's start before it, its position jumping back
     * and on again. As on the Apple TV.
     */
    private var landingHold = false
    /// The landing under way, which a newer seek, load or stop drops.
    private var landing = 0
    /// A seek the engine was asked for on a catch-up, which a refusal asks the archive again for.
    private var archiveSeek: Double?

    /// The page goes on seeing the video where it was, buffering: a reopened load that hasn't loaded or
    /// landed yet, a load landing, or a retry waiting (`recoverCatchUp`).
    private var holding: Bool {
        landingHold || (reopenedLoad && !loadedThisLoad) || recoveryWait != nil
    }

    /// A catch-up read straight through from its archive, which the engine can't reload partway or switch
    /// the audio of: the app asks its archive again from a minute instead.
    private var catchUpReadsStraight: Bool {
        archive != nil && readsStraight && loadedURL != nil && !ended && !engine.isLive
    }

    /// The video is read straight through from its start: the page or a reload asked for it so, or the engine
    /// found it can only be (a forward-only source it promotes itself).
    private var readsStraight: Bool {
        JSON.flag(lastLoad?["sequential"]) == true || foundStraight || engine.isSequentialOrigin
    }
    /// The engine found the video playing can only be read straight through, kept for the video: the engine
    /// forgets it as its session goes, a break's included.
    private var foundStraight = false

    /// The page's length for the video, which a catch-up's seek bar runs over whichever minute its address
    /// now starts at.
    private var pageLength: Double?

    /// The length the page is told: a catch-up's whole programme, wherever its address now starts.
    private func shownDuration(_ duration: Double) -> Double {
        guard let archive else { return duration }
        return pageLength ?? archive.length
    }

    // MARK: A catch-up's breaks

    /**
     * A catch-up whose read broke off, asked for again (`recoverCatchUp`). A straight read can't pick up at a
     * byte, so the engine leaves the recovery to the app. Cleared by a new programme and by the page's seeks.
     * Ported from the Apple TV app.
     */
    private enum CatchUpFailure: Equatable { case noAnswer, status, refused }
    private struct CatchUpRecovery {
        /// Where in the programme the last retry asked to play from.
        var seconds: Double
        /// Where in the programme the stream broke: how far the read had got, ahead of the playhead by up to
        /// what it buffers. A retry that breaks there again is the archive's damage, which is skipped past.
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
    private var catchUpRecovery: CatchUpRecovery?
    /// A retry waiting before it asks the archive again (`catchUpBackoff`), which a seek, a load or a stop drops.
    private var recoveryWait: Task<Void, Never>?
    /// A retry that came due while the app was in the background, made as it comes back (`cameBack`).
    private var retryOnReturn: Double?
    /// The catch-up playing showed a picture, so a failure is its stream breaking off, not an archive that isn't there.
    private var catchUpPlayed = false
    /// The archive sent media for the load under way (a picture, or its read grew), so a failure after it is
    /// its stream breaking again rather than no answer.
    private var mediaSinceReopen = false
    /// How far into the programme this load's read got, the playhead or the buffer, whichever is further:
    /// kept as it goes (`noteReached`), as the engine's clock may be reset by the time a failure is reported.
    private var attemptReached: Double = 0
    /// A catch-up read straight through: a minute ahead (`LoadOptions.forwardBufferSegments`), as on the Apple TV.
    private static let catchUpWindowSegments = 15
    /// Tries at one place the panel answered with an error status before the minute is skipped.
    private static let catchUpStatusTries = 2
    /// Tries at one place the panel refused (401, 403, a metered 429) before the failure goes to the page: a
    /// panel at its connection limit refuses while it still counts the connection that just broke.
    private static let catchUpRefusedTries = 3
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
    /// The programme's breaks, for the diagnostics: how many, the minutes skipped, and the last few.
    private var catchUpBreaks = 0
    private var catchUpSkippedMinutes = 0
    private var catchUpBreakLog: [String] = []

    init(engine: AetherEngine, overlay: SubtitleOverlayView, thumbnails: ThumbnailStore, send: @escaping ([String: Any]) -> Void) {
        self.engine = engine
        self.overlay = overlay
        self.thumbnails = thumbnails
        self.send = send
        nowPlaying = NowPlaying(engine: engine)
        nowPlaying.onKey = { [weak self] key in self?.send(["type": "media-key", "key": key]) }
        observe()
    }

    // MARK: - From the engine

    private func observe() {
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in self?.wentAway() }
            .store(in: &bag)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.cameBack() }
            .store(in: &bag)
        engine.$state
            .sink { [weak self] state in self?.stateChanged(state) }
            .store(in: &bag)
        engine.$isBuffering.removeDuplicates()
            .sink { [weak self] buffering in
                guard let self else { return }
                // Held, the page goes on seeing buffering until the video plays where it asked.
                self.state(["buffering": buffering || self.holding])
            }
            .store(in: &bag)
        engine.$isSeeking.removeDuplicates()
            .sink { [weak self] seeking in
                guard let self else { return }
                self.state(["seeking": seeking])
                // mpv's playback-restart: the picture shows from the new place.
                if !seeking, self.restarted { self.event("restart") }
            }
            .store(in: &bag)
        engine.$duration.removeDuplicates()
            .sink { [weak self] duration in
                guard let self, duration > 0 else { return }
                self.state(["durationMs": JSON.finite(self.shownDuration(duration) * 1000)])
            }
            .store(in: &bag)
        engine.clock.$currentTime
            .throttle(for: .milliseconds(250), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] seconds in
                guard let self, self.loadedURL != nil else { return }
                self.noteReached()
                // Held, the page keeps the place it asked for: the load's clock starts at the minute's start.
                guard !self.holding else { return }
                self.shownSeconds = seconds + self.archiveOffset
                self.state(["positionMs": JSON.finite(self.shownSeconds * 1000)])
            }
            .store(in: &bag)
        engine.$residentRanges
            .throttle(for: .seconds(1), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] ranges in
                guard let self else { return }
                self.noteReached()
                let shift = self.archiveOffset
                self.state(["buffered": ranges.map { ["startMs": JSON.finite(($0.lowerBound + shift) * 1000), "endMs": JSON.finite(($0.upperBound + shift) * 1000)] }])
            }
            .store(in: &bag)
        Publishers.CombineLatest(engine.$audioTracks, engine.$subtitleTracks)
            .debounce(for: .milliseconds(50), scheduler: RunLoop.main)
            .sink { [weak self] _, _ in
                guard let self, !self.restoringPicks else { return }
                self.pickNativeSubtitle()
                self.sendTracks()
            }
            .store(in: &bag)
        // A stream whose subtitles AVPlayer would draw itself: its lines are read off the item and
        // drawn in the overlay, in the page's style, AVPlayer's own rendering held back.
        // Only there: elsewhere AVPlayer's rendering is what Picture in Picture shows.
        Publishers.CombineLatest(engine.$currentAVPlayerItem, engine.$videoRoute)
            .receive(on: RunLoop.main)
            .sink { [weak self] item, route in self?.captions.attach(to: route == .remoteBypass ? item : nil) }
            .store(in: &bag)
        // A reopened load's picks reach the page once they're put back (`restorePicks`).
        engine.$activeAudioTrackIndex.removeDuplicates()
            .sink { [weak self] index in
                guard let self, !self.restoringPicks else { return }
                self.state(["audio": JSON.id(index)])
            }
            .store(in: &bag)
        engine.$activeSubtitleTrackIndex.removeDuplicates()
            .sink { [weak self] index in
                guard let self else { return }
                // `@Published` tells before it stores, so the overlay's clock is told which track it's for.
                self.setOverlayTime(self.engine.clock.sourceTime, active: index)
                guard !self.restoringPicks else { return }
                self.state(["subtitle": JSON.id(index.map { self.pageSubtitleID($0) })])
            }
            .store(in: &bag)
        // The list it's about to hold: `@Published` tells before it stores the value, so reading
        // `engine.mediaChapters` here gave the old list, which for a new file was the empty one, and the
        // page never got the file's chapters (no Chapters button, no marks on the seek bar).
        engine.$mediaChapters
            .sink { [weak self] chapters in self?.sendChapters(chapters) }
            .store(in: &bag)
        engine.$subtitleCues
            .sink { [weak self] cues in self?.overlay.setCues(cues) }
            .store(in: &bag)
        overlay.follow(engine, into: &bag)
        engine.clock.$sourceTime
            .sink { [weak self] seconds in self?.setOverlayTime(seconds) }
            .store(in: &bag)
        engine.seekEvents
            .sink { [weak self] event in self?.archiveSeekEvent(event) }
            .store(in: &bag)
        engine.$isSequentialOrigin.removeDuplicates()
            .sink { [weak self] straight in
                guard let self, straight, self.loadedURL != nil else { return }
                self.foundStraight = true
            }
            .store(in: &bag)
        engine.clock.$seekableLiveRange
            .sink { [weak self] range in self?.liveRangeChanged(range) }
            .store(in: &bag)
        Publishers.CombineLatest(engine.$sourceVideoWidth, engine.$sourceVideoHeight)
            .sink { [weak self] width, height in
                guard let self else { return }
                let aspect = self.engine.sourceVideoPixelAspectRatio
                self.overlay.videoSize = CGSize(width: Double(width) * (aspect > 0 ? aspect : 1), height: Double(height))
            }
            .store(in: &bag)
        engine.$hasFirstFrameReadyForDisplay.removeDuplicates()
            .sink { [weak self] ready in
                guard let self, ready else { return }
                // A picture ready is the archive answering, held to land or not.
                if self.loadedURL != nil {
                    self.catchUpPlayed = true
                    self.mediaSinceReopen = true
                }
                guard !self.restarted else { return }
                self.restarted = true
                self.event("restart")
            }
            .store(in: &bag)
        engine.sourceAuthorizationRefused
            .sink { [weak self] status in self?.lastStatus = status }
            .store(in: &bag)
    }

    private func stateChanged(_ state: PlaybackState) {
        switch state {
        case .idle:
            // A reopened load replacing the session, or a retry waiting: the same video going on.
            guard !holding else { break }
            self.state(["idle": true, "paused": wantsPaused])
        case .loading:
            self.state(["idle": false])
        case .playing:
            self.state(["idle": false, "paused": false])
        case .paused:
            // Held paused to land, the page sees buffering, not a pause.
            guard !holding else { break }
            self.state(["idle": false, "paused": true])
        case .seeking:
            break
        case .ended:
            // A catch-up of a programme still on air reads on in its archive rather than ending.
            if readOnInArchive() { return }
            end("eof", error: nil)
        case .error(let message):
            if loadSequentially() { return }
            if recoverCatchUp(message) { return }
            end("error", error: message)
        @unknown default:
            break
        }
        nowPlaying.update(playing: state == .playing)
    }

    // MARK: - Away from the app

    /// When the app left the screen with a title loaded, and where that title was.
    private var away: (since: Date, at: Double)?
    /// Where coming back loaded the title again from, which holds until that load has played.
    private var reopenedFrom: Double?

    private func wentAway() {
        away = hasMedia ? (Date(), engine.currentTime) : nil
        // Leaving pauses, as in the Android app, unless the Picture in Picture window takes the
        // video or Play in the background is on. The window starts as the app leaves, so it's
        // looked for a moment later.
        guard hasMedia, !playsInBackground else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.hasMedia, !self.playsInBackground, !self.inPictureInPicture(),
                  UIApplication.shared.applicationState != .active, self.engine.state == .playing else { return }
            AppLog.info("player", "left the app: paused, as Play in the background is off")
            self.change(["paused": true])
        }
    }

    /// Back in the app. A paused title, or a playing one the engine doesn't keep for its sound, is
    /// released in the background (AetherEngine's background behaviour), and the engine says so: it's
    /// loaded again where it was and waits paused, as the TV apps do. Without this it stayed on its
    /// spinner until it was replayed from the page.
    private func cameBack() {
        let away = self.away
        self.away = nil
        // A catch-up's retry that came due in the background (`recoverCatchUp`), made now.
        if let seconds = retryOnReturn {
            retryOnReturn = nil
            guard archive != nil, loadedURL != nil, !ended else { return }
            AppLog.info("player", "back from the background: the catch-up's retry from \(Int(seconds))s")
            reopenArchive(at: seconds)
            return
        }
        guard hasMedia else { return }
        if engine.needsForegroundVideoRestore {
            // A catch-up read straight through can't be reloaded where it is: its archive again from here.
            if catchUpReadsStraight {
                AppLog.info("player", "back from the background: the catch-up's archive again from \(Int(shownSeconds))s")
                wantsPaused = true
                reopenArchive(at: shownSeconds)
                return
            }
            let generation = self.generation
            AppLog.info("player", "back from the background: restoring at \(Int(engine.currentTime + archiveOffset))s")
            wantsPaused = true
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.engine.reloadAtCurrentPosition()
                    guard generation == self.generation else { return }
                    self.engine.pause()
                } catch {
                    guard generation == self.generation, self.hasMedia else { return }
                    AppLog.warn("player", "restore failed (\(error.localizedDescription)); opening again")
                    self.reopen()
                }
            }
            return
        }
        // iOS suspends an app that isn't playing in the background or in Picture in Picture, and
        // the stream's connections don't outlive that. A title that stood still while the app was
        // away a while is loaded again where it was, as replaying it from the page would.
        guard let away else { return }
        let gone = Date().timeIntervalSince(away.since)
        guard gone >= 20 else { return }
        // Playing on in the background or in the window, it kept up.
        guard engine.currentTime - away.at < gone / 2 else { return }
        if engine.state != .playing { wantsPaused = true }
        AppLog.info("player", "back after \(Int(gone))s with the title still")
        reopen()
    }

    /// The page's last load again, where the title is, or for live, at the edge. A catch-up's archive is
    /// asked for again from where it is, as the same video going on.
    private func reopen() {
        if catchUpReadsStraight { return reopenArchive(at: shownSeconds) }
        guard var message = lastLoad else { return }
        let live = JSON.flag(message["live"]) == true
        let position = engine.currentTime + archiveOffset
        AppLog.info("player", "loading it again at \(Int(position))s")
        message["startMs"] = live ? 0 : JSON.finite(max(position, 0) * 1000)
        reopenedFrom = position
        load(message)
    }

    private func state(_ fields: [String: Any]) {
        var message = fields
        message["type"] = "player-state"
        send(message)
    }

    private func event(_ name: String) {
        send(["type": "player-event", "name": name])
    }

    /// The engine's seek, or for a catch-up archive read straight through, where the session can't
    /// reach: the archive asked for again from that minute, landing on the second once it holds it.
    private func seek(to seconds: Double, exact: Bool) {
        // A landing under way gives way to the page's seek.
        landing += 1
        archiveSeek = nil
        guard archive != nil, lastLoad != nil, !engine.isLive, readsStraight else {
            Task { await engine.seek(to: seconds, exact: exact) }
            return
        }
        // A catch-up's retries count from where the page now asks for.
        catchUpRecovery = nil
        let local = seconds - archiveOffset
        // What the session holds up to where it has read lands from its cache. Not while a retry waits or a
        // reopened load still opens, which would land where it was asked for over this seek.
        if recoveryWait == nil, loadedThisLoad, !ended,
           local >= 0, let held = engine.residentRanges.last, held.contains(local) {
            archiveSeek = seconds
            shownSeconds = seconds
            Task { [weak self] in
                await self?.engine.seek(to: local, exact: exact)
                // Held to land, the page's seek took the landing's place.
                self?.endLandingHold()
            }
            return
        }
        reopenArchive(at: seconds)
    }

    /**
     * The archive asked for again from the minute `seconds` into the programme fall in, as the same video
     * going on (`reopenedLoad`): the page keeps its picks and added subtitles, and the load lands on
     * `seconds` once its read holds them (`land(within:)`).
     */
    private func reopenArchive(at seconds: Double) {
        guard let archive, var message = lastLoad else { return }
        recoveryWait?.cancel()
        recoveryWait = nil
        retryOnReturn = nil
        let offset = archive.offset(for: seconds)
        message["url"] = archive.address(from: offset)
        message["archiveOffsetS"] = offset
        message["sequential"] = true
        message["startMs"] = 0
        let within = seconds - offset
        landWithin = within > 1 ? within : nil
        shownSeconds = seconds
        AppLog.info("player", "catch-up: its archive asked for again from \(Int(offset))s, for \(Int(seconds))s")
        load(message, reopen: true)
    }

    /// The engine's word on a seek: one a catch-up's read doesn't hold asks its archive for that minute.
    private func archiveSeekEvent(_ event: SeekEvent) {
        guard let wanted = archiveSeek else { return }
        switch event.outcome {
        case .rejected(.sourceNotSeekable):
            archiveSeek = nil
            guard archive != nil, loadedURL != nil, !ended else { return }
            AppLog.info("player", "catch-up: \(Int(wanted))s isn't in what the read holds")
            reopenArchive(at: wanted)
        case .began:
            break
        default:
            archiveSeek = nil
        }
    }

    /**
     * A load from the minute a place falls in: on to the second asked for once the read holds it, which a
     * straight read reaches at the link's speed. Given up after `landWait`, or `landWaitLongest` for a read
     * that keeps growing. Held paused to land, a read that stops growing for `heldLandStall` plays meanwhile,
     * in case the paused video stopped its read-ahead; it lands when the read gets there. As on the Apple TV.
     */
    private func land(within seconds: Double) {
        landing += 1
        let generation = self.generation, token = landing
        Task { [weak self] in
            let began = ProcessInfo.processInfo.systemUptime
            var until = began + Self.landWait
            var grew: (at: TimeInterval, buffered: Double)?
            while ProcessInfo.processInfo.systemUptime < until {
                guard let self, generation == self.generation, token == self.landing, !self.ended else { return }
                let buffered = self.engine.clock.bufferedPosition
                if buffered >= seconds + 1 { break }
                let now = ProcessInfo.processInfo.systemUptime
                if buffered > (grew?.buffered ?? 0) {
                    grew = (now, buffered)
                    // The archive answered with media, even with the video held.
                    self.mediaSinceReopen = true
                    self.noteReached()
                    until = min(max(until, now + Self.heldLandStall), began + Self.landWaitLongest)
                } else if self.landingHold, let grew, now - grew.at >= Self.heldLandStall {
                    AppLog.info("player", "catch-up: the read stopped at \(Int(buffered))s of \(Int(seconds))s while held to land; playing meanwhile")
                    self.endLandingHold()
                    until = now + Self.landWait
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard let self, generation == self.generation, token == self.landing, !self.ended else { return }
            await self.engine.seek(to: seconds)
            guard generation == self.generation, token == self.landing else { return }
            self.endLandingHold()
        }
    }

    private static let landWait: TimeInterval = 15
    /// The longest a landing waits on a read that keeps growing.
    private static let landWaitLongest: TimeInterval = 60
    /// How long a held landing waits on a read that has stopped growing before it plays meanwhile.
    private static let heldLandStall: TimeInterval = 3

    /// A load has landed, or given up on it: it plays, unless the page paused it meanwhile.
    private func endLandingHold() {
        guard landingHold else { return }
        landingHold = false
        guard loadedURL != nil, !ended else { return }
        if wantsPaused { engine.pause() } else { engine.play() }
        state(["buffering": engine.isBuffering, "paused": wantsPaused,
               "positionMs": JSON.finite((engine.currentTime + archiveOffset) * 1000)])
    }

    /// Brings `attemptReached` up to what the engine's clock says now, once this load has loaded (before,
    /// the clock may still be the last load's).
    private func noteReached() {
        guard loadedURL != nil, loadedThisLoad, archive != nil else { return }
        let reached = archiveOffset + max(engine.clock.currentTime, engine.clock.bufferedPosition)
        if reached.isFinite { attemptReached = max(attemptReached, reached) }
    }

    /**
     * A catch-up from an archive whose read ended short of the programme's length: the panel held the
     * programme only up to when it was asked for, as it was still on air, and it has recorded more since.
     * It's asked for again from the start of the minute it got to, as a seek past what was read is, and
     * the page, which isn't told it ended, plays on, as far behind the channel as before. Up to a minute
     * is seen again; panels send an archive at about real time, so landing on the second stood still.
     * Only after a read of `archiveReadOnSeconds` or more: about as much more has been recorded in that
     * time, so a short one means it has nearly caught the channel up, and it ends as before, where the
     * page goes on to the live channel. Within `archiveEndSeconds` of the programme's length, it ended
     * where the programme did, and ends too. Needs no clock: the address's start is in the panel's own
     * time zone. As on the Apple TV. Returns whether it read on.
     */
    private func readOnInArchive() -> Bool {
        guard let archive, lastLoad != nil, !ended, !engine.isLive, let began = readBegan else { return false }
        let reached = engine.currentTime + archiveOffset
        let readFor = ProcessInfo.processInfo.systemUptime - began
        guard reached > 0, reached < archive.length - Self.archiveEndSeconds, readFor >= Self.archiveReadOnSeconds
        else { return false }
        // The minute's start, which the archive's address starts at, so there's nothing to land on.
        let offset = archive.offset(for: reached)
        AppLog.info("player", "catch-up: its archive ended at \(Int(reached))s of \(Int(archive.length))s after "
            + "\(Int(readFor))s, still being recorded; asked for again")
        reopenArchive(at: offset)
        return true
    }
    /// When this load asked for its video: a catch-up's archive held what had been recorded by then.
    private var readBegan: TimeInterval?
    /// A read shorter than this ends at the channel's edge, near enough to go on to it live.
    private static let archiveReadOnSeconds: TimeInterval = 120
    /// An end this near the programme's length is the programme's own.
    private static let archiveEndSeconds: Double = 90

    /// Once per title: a source the engine found fabricating byte ranges, loaded again to read
    /// straight through. Mid-video, as on the Apple TV, it's the same video going on (`reopenedLoad`), its
    /// picks and added subtitles kept, and a catch-up's archive picks up where it was, or where the page
    /// asked it to start, from that minute. True when it did.
    private func loadSequentially() -> Bool {
        guard engine.errorInfo?.kind == .sourceFabricatesRanges, !ended, var message = lastLoad,
              JSON.flag(message["sequential"]) != true, JSON.flag(message["live"]) != true else { return false }
        AppLog.warn("player", "origin fabricates ranges; loading again as sequential")
        message["sequential"] = true
        lastLoad = message
        let resume = max(shownSeconds, (JSON.number(message["startMs"]) ?? 0) / 1000)
        if archive != nil, resume > 1 {
            reopenArchive(at: resume)
        } else {
            load(message, reopen: pageHeardLoaded)
        }
        return true
    }

    /*
     * A catch-up from an archive whose stream broke off once it played: asked for again from where it was,
     * as the same video going on (`reopenedLoad`). What happens to the retry tells the kinds of break apart:
     * - the panel has nothing for that minute (404, 410): on from the minute after;
     * - the panel answered with another error status (a 500 or 502 for a file it lacks): the same place once
     *   more after a wait, then the minute after;
     * - no answer at all (a timeout, a reset, no network): the same place after a wait, 1 s, then 2, 4, 8 and
     *   16, then the failure goes to the page;
     * - a refusal (401, 403, 429): the panel's connection limit, most likely, so the same place after the same
     *   waits, three times, never a skip;
     * - broken again where it had: once more at the same place, as a retry's read refills to about the last
     *   break either way; a second time, the archive is damaged there and the minute after it is next.
     * Past the programme's end it ends as played through, and the page goes on to the channel if it's still
     * on air. A certificate rejection or a full disk still goes to the page. Ported from the Apple TV app.
     * Returns whether it took the failure on.
     */
    private func recoverCatchUp(_ error: String) -> Bool {
        guard let archive, catchUpPlayed, loadedURL != nil, !ended, !engine.isLive, readsStraight,
              JSON.flag(lastLoad?["live"]) != true else { return false }
        let info = engine.errorInfo
        if let kind = info?.kind, kind == .sourceCertificateRejected || kind == .storageExhausted { return false }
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
        // The read runs ahead of the playhead, and the engine reports the break as the read fails: the break
        // is where the read got, the place to go on from is the playhead.
        let breakAt = max(reached, shownSeconds)
        let next: CatchUpRecovery
        let why: String
        if let last = catchUpRecovery, breakAt < last.breakAt + Self.catchUpProgressSeconds {
            // An open that loaded is the archive answering too: its probe read the minute's media.
            let answered = mediaSinceReopen || loadedThisLoad
            let againThere = !refused && answered && reached >= last.breakAt - 1
            // Broken again where it had, a second time: a retry refills its read to about the last break
            // whether or not the archive is damaged there, so once is the network as likely as the archive.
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
                    ?? (answered ? "it broke at \(Int(reached))s, short of where it had" : "no answer from the archive")
            }
        } else if gap {
            // A seek or a skip into a stretch the panel has nothing for: on from the minute after, at once.
            let past = Double(Int(breakAt / 60) + 1) * 60
            next = CatchUpRecovery(seconds: past, breakAt: past, skips: 1, tries: 1)
            why = "the archive has nothing there"
        } else {
            next = CatchUpRecovery(seconds: shownSeconds, breakAt: breakAt, skips: 0, tries: 1, failure: failure)
            why = refused ? "the panel refused it (\(status.map(String.init) ?? "metered"))" : "the stream broke off"
        }
        let skipped = next.skips > (catchUpRecovery?.skips ?? 0)
        if Int(next.seconds / 60) >= Int((archive.length / 60).rounded(.up)) {
            AppLog.info("player", "catch-up: \(why) (\(error)) with no minute of the archive left: ended")
            noteBreak("\(why); no minute of the archive left, ended", skipped: false)
            catchUpRecovery = nil
            landingHold = false
            restoringPicks = false
            end("eof", error: nil)
            return true
        }
        let limit = refused ? Self.catchUpRefusedTries : Self.catchUpTries
        guard next.skips <= Self.catchUpSkips, next.tries <= limit else {
            AppLog.warn("player", "catch-up: gave up at \(Int(shownSeconds))s (\(why), \(error)), "
                + "\(limit) tries at one place or \(Self.catchUpSkips) minutes skipped")
            noteBreak("\(why); gave up", skipped: false)
            catchUpRecovery = nil
            landingHold = false
            restoringPicks = false
            return false
        }
        catchUpRecovery = next
        let wait = Self.catchUpBackoff(next.tries)
        AppLog.info("player", "catch-up: \(why) at \(Int(shownSeconds))s, read to \(Int(reached))s (\(error)): its archive again from "
            + "\(Int(next.seconds))s in \(Int(wait))s, try \(next.tries), \(next.skips) minutes skipped")
        noteBreak("\(why); again from \(Int(next.seconds))s after \(Int(wait))s, try \(next.tries)", skipped: skipped)
        let generation = self.generation
        recoveryWait = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self, !Task.isCancelled, generation == self.generation, self.recoveryWait != nil else { return }
            self.recoveryWait = nil
            // Not in the background, where the load would open a connection iOS may suspend.
            if UIApplication.shared.applicationState == .background {
                AppLog.info("player", "catch-up: the retry waits for the app to come back")
                self.retryOnReturn = next.seconds
                return
            }
            self.reopenArchive(at: next.seconds)
        }
        // The page goes on seeing buffering through the wait, where it was.
        state(["buffering": true])
        return true
    }

    /// A catch-up's break, for the diagnostics.
    private func noteBreak(_ what: String, skipped: Bool) {
        catchUpBreaks += 1
        if skipped { catchUpSkippedMinutes += 1 }
        let time = Date().formatted(date: .omitted, time: .standard)
        catchUpBreakLog.append("\(time) at \(Int(shownSeconds))s: \(what)")
        if catchUpBreakLog.count > 5 { catchUpBreakLog.removeFirst(catchUpBreakLog.count - 5) }
    }

    private func end(_ reason: String, error: String?) {
        guard !ended, loadedURL != nil else { return }
        ended = true
        var message: [String: Any] = ["type": "player-ended", "reason": reason, "error": JSON.orNull(error)]
        if reason == "error" {
            if let lastStatus { message["status"] = lastStatus }
            if let info = engine.errorInfo { message["cause"] = info.message }
            AppLog.warn("player", "ended with an error: \(error ?? "?") status=\(lastStatus.map(String.init) ?? "-")")
        } else {
            AppLog.info("player", "ended reason=\(reason)")
        }
        send(message)
    }

    private func trackJSON(_ track: TrackInfo, type: String) -> [String: Any]? {
        guard track.id >= 0 else { return nil }
        // An added subtitle goes by the id the page knows it by, which a reopened load keeps (`addedSubtitles`).
        let added = type == "subtitle" ? addedSubtitles.first { $0.engineID == track.id } : nil
        var json: [String: Any] = [
            "id": String(added?.pageID ?? track.id),
            "type": type,
            "default": track.isDefault,
            "forced": track.isForced,
            "hearingImpaired": track.isHearingImpaired,
            "visualImpaired": track.isVisualImpaired,
            "external": track.isExternal,
        ]
        if !track.name.isEmpty { json["title"] = track.name }
        if let language = track.language, !language.isEmpty { json["language"] = language }
        if !track.codec.isEmpty { json["codec"] = track.codec }
        if let url = added?.url { json["url"] = url }
        return json
    }

    /// On a remote HLS stream the subtitles are AVPlayer's renditions, listed once its playlist is
    /// read and left unpicked by the user's languages. With subtitles set to Always, the
    /// first in the user's languages is picked as they arrive; a choice in the player replaces it.
    private func pickNativeSubtitle() {
        guard !nativePicked, !nativePickLanguages.isEmpty, engine.videoRoute == .remoteBypass,
              !engine.subtitleTracks.isEmpty else { return }
        nativePicked = true
        guard engine.activeSubtitleTrackIndex == nil else { return }
        // The user's types, best first, as the web app ranks them; forced-only tracks never lead.
        let order = nativePickTypes.isEmpty ? ["normal", "sdh", "forced", "signs"] : nativePickTypes
        func rank(_ track: TrackInfo) -> Int {
            let type = Self.subtitleType(track)
            return type == "forced" ? order.count + 1 : (order.firstIndex(of: type) ?? order.count)
        }
        for wanted in nativePickLanguages.map(Self.languageKey) {
            let matching = engine.subtitleTracks.filter { $0.language.map(Self.languageKey) == wanted }
            if let track = matching.min(by: { rank($0) < rank($1) }), !track.isForced {
                AppLog.info("subtitles", "picked the stream's \(track.language ?? "?") \(Self.subtitleType(track)) subtitles")
                engine.selectSubtitleTrack(index: track.id)
                return
            }
        }
    }

    /// A track's type as the web app tells them apart: forced, SDH (for the hard of hearing),
    /// signs and songs, or normal.
    static func subtitleType(_ track: TrackInfo) -> String {
        let name = track.name.lowercased()
        if track.isForced { return "forced" }
        if track.isHearingImpaired || name.contains("sdh") || name.contains("hearing") || name.contains("cc") { return "sdh" }
        if name.contains("sign") || name.contains("song") { return "signs" }
        return "normal"
    }

    /// A language tag or code as one key, so "en", "eng" and "en-US" match, as do the
    /// bibliographic codes Jellyfin keeps ("ger") and the terminology ones ("deu").
    static func languageKey(_ tag: String) -> String {
        let base = tag.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? ""
        let bibliographic = ["ger": "de", "fre": "fr", "chi": "zh", "dut": "nl", "cze": "cs", "gre": "el", "per": "fa",
                             "rum": "ro", "slo": "sk", "alb": "sq", "arm": "hy", "baq": "eu", "bur": "my", "geo": "ka",
                             "ice": "is", "mac": "mk", "mao": "mi", "may": "ms", "tib": "bo", "wel": "cy"]
        if let code = bibliographic[base] { return code }
        return Locale.Language(identifier: base).languageCode?.identifier(.alpha2) ?? base
    }

    private func sendTracks() {
        let tracks = engine.audioTracks.compactMap { trackJSON($0, type: "audio") }
            + engine.subtitleTracks.compactMap { trackJSON($0, type: "subtitle") }
        send(["type": "player-tracks", "tracks": tracks])
    }

    private func sendChapters(_ list: [ChapterInfo]? = nil) {
        let chapters: [[String: Any]] = (list ?? engine.mediaChapters).map { chapter in
            var json: [String: Any] = ["startMs": JSON.finite(chapter.startSeconds * 1000)]
            if !chapter.name.isEmpty { json["title"] = chapter.name }
            return json
        }
        send(["type": "player-chapters", "chapters": chapters])
    }

    private func sendAll() {
        var full: [String: Any] = [
            "idle": loadedURL == nil,
            "paused": loadedURL == nil ? wantsPaused : engine.state != .playing,
            "buffering": engine.isBuffering,
            "seeking": engine.isSeeking,
            "volume": volume,
            "maxVolume": 1.0,
            "muted": muted,
            "speed": speed,
            "audio": JSON.id(engine.activeAudioTrackIndex),
            "subtitle": JSON.id(engine.activeSubtitleTrackIndex.map { pageSubtitleID($0) }),
        ]
        if holding { full["buffering"] = true }
        if loadedURL != nil {
            full["positionMs"] = JSON.finite((holding ? shownSeconds : engine.currentTime + archiveOffset) * 1000)
            if engine.duration > 0 { full["durationMs"] = JSON.finite(shownDuration(engine.duration) * 1000) }
            if let range = lastLiveRange {
                full["liveRange"] = ["startMs": Double(range.start) * 1000, "endMs": Double(range.end) * 1000]
            }
        }
        state(full)
        // A reopened load's tracks go once its picks are back (`restorePicks`).
        if !restoringPicks { sendTracks() }
        sendChapters()
    }

    private func reject(_ reason: String) {
        AppLog.warn("player", "refused: \(reason)")
        send(["type": "error", "message": reason])
    }

    // MARK: - From the page

    /// False for a message that isn't the player's.
    func handle(_ type: String, _ message: [String: Any]) -> Bool {
        switch type {
        case "player-load":
            reopenedFrom = nil
            load(resumed(message))
        case "player-stop": stop()
        case "player-set": change(message)
        case "player-seek":
            guard let ms = JSON.number(message["positionMs"]) else { break }
            let exact = (JSON.number(message["snapMs"]) ?? 0) <= 0
            seek(to: max(ms, 0) / 1000, exact: exact)
        // Go live inside a live channel's rewind window, without opening it again.
        case "player-live-edge":
            guard loadedURL != nil, !ended, engine.isLive else { break }
            Task { await engine.seekToLiveEdge() }
        case "player-subtitle-add": addSubtitle(message)
        case "subtitle-file": addSubtitleFile(message)
        case "player-style": style(message)
        case "player-sync": sendAll()
        case "player-thumbnail": thumbnail(message)
        case "player-subtitle-index":
            // Every line of the file's own subtitles, which the page's subtitle sync matches against.
            Task { [weak self] in
                guard let self else { return }
                let current = self.generation
                let tracks = await self.subtitleTimelines()
                guard current == self.generation else { return }
                self.send(["type": "player-subtitle-index", "tracks": tracks.map { $0 as Any } ?? NSNull()])
            }
        case "player-subtitle-lines":
            lineWatch?.cancel()
            guard let track = message["track"] as? String else { break }
            lineWatch = Task { [weak self] in
                guard let self else { return }
                let current = self.generation
                let tracks = await self.subtitleTimelines()
                guard !Task.isCancelled, current == self.generation else { return }
                self.send(["type": "player-subtitle-lines", "track": track, "lines": tracks?[track] ?? []])
            }
        case "player-stats-overlay":
            // A page of stats, or none; the app has the one page.
            statsOverlay(message["page"] is String)
        case "player-skips", "player-controls", "player-unqueue":
            break
        case "player-settings":
            if let delay = JSON.number(message["audioDelayMs"]) { engine.setAudioDelay(delay / 1000) }
            setShaping(message)
            // Read at the next load, as on the Apple TV: none of them can change under a playing video.
            if let on = JSON.flag(message["dolbyVision"]) { dolbyVision = on }
            if let on = JSON.flag(message["dolbyVisionFel"]) { dolbyVisionFel = on }
            if let on = JSON.flag(message["objectAudio"]) { objectAudio = on }
            if let on = JSON.flag(message["hardwareDecoding"]) { hardwareDecoding = on }
            if let on = JSON.flag(message["upscaling"]) { setUpscaling(on) }
            if let minutes = JSON.number(message["liveRewindMinutes"]) { liveRewindMinutes = max(minutes, 0) }
        case "now-playing":
            let item = message["item"] as? [String: Any]
            nowPlaying.setItem(item)
            // Settings > Player > Leaving the app, as the Android app reads them.
            if let item {
                playsInBackground = JSON.flag(item["background"]) == true
                leavingChanged(JSON.flag(item["pip"]) != false)
            }
        default:
            return false
        }
        return true
    }

    /// The Sound settings as the engine shapes audio, which a playing title takes up where it is.
    private func setShaping(_ message: [String: Any]) {
        let channels = ["stereo": 2, "5.1": 6, "7.1": 8][message["audioChannels"] as? String ?? "auto"]
        let next = AudioShaping(
            maxChannels: channels,
            dialogueGainDB: JSON.number(message["dialogueBoost"]) ?? 0,
            compressor: JSON.flag(message["nightMode"]) == true ? .night : nil,
            binaural: JSON.flag(message["binaural"]) == true
        )
        guard next != shaping else { return }
        shaping = next
        AppLog.info("player", "audio shaping \(next.summary)")
        if loadedURL != nil { engine.setAudioShaping(next) }
    }

    /// An http(s) address, or a finished download's file inside the app's downloads folder,
    /// which the page names by the path the queue reported.
    static func playable(_ text: String) -> URL? {
        if let url = URL(string: text), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            return url
        }
        return DownloadQueue.shared.localFile(text)
    }

    /// A page that loads again never owns the video the last one started.
    /// - Parameter reopens: the page loads again on the player's own page, which opens the
    ///   title again by itself, from where it was first started. It starts where it was instead.
    func pageLoading(reopens: Bool = false) {
        resumeAt = nil
        // A catch-up read straight through is reopened by its archive, which this can't resume.
        if reopens, hasMedia, JSON.flag(lastLoad?["live"]) != true, !catchUpReadsStraight {
            // Coming back may have just loaded it again, which hasn't reached its place yet.
            let seconds = max(engine.currentTime, reopenedFrom ?? 0)
            if seconds >= 1 {
                resumeAt = (seconds * 1000, Date().addingTimeInterval(120))
                AppLog.info("player", "the page loads again; its title starts again at \(Int(seconds))s")
            }
        }
        if loadedURL != nil { stop() }
        nowPlaying.setItem(nil)
    }

    /// Where the title the page reopens after loading again starts, for a while.
    private var resumeAt: (ms: Double, until: Date)?

    /// The page's first load after it loaded again, from where its title was stopped.
    private func resumed(_ message: [String: Any]) -> [String: Any] {
        guard let resume = resumeAt else { return message }
        resumeAt = nil
        guard Date() < resume.until, JSON.flag(message["live"]) != true, JSON.flag(message["append"]) != true,
              (JSON.number(message["startMs"]) ?? 0) < resume.ms else { return message }
        var message = message
        message["startMs"] = resume.ms
        return message
    }

    /// A trailer AVPlayer reads as it is: YouTube's HLS, or an address naming HLS or a container AVFoundation
    /// opens. One in Matroska, WebM or the like stays on the engine.
    private static func playsOnAVPlayer(_ url: URL) -> Bool {
        guard url.scheme?.lowercased().hasPrefix("http") == true else { return false }
        let host = url.host?.lowercased() ?? ""
        return host == "googlevideo.com" || host.hasSuffix(".googlevideo.com")
            || ["m3u8", "m3u", "mp4", "m4v", "mov"].contains(url.pathExtension.lowercased())
    }

    /// - Parameter reopen: the same video going on from another place (`reopenedLoad`), a catch-up's archive
    ///   asked for again; otherwise a video the page loads.
    private func load(_ message: [String: Any], reopen: Bool = false) {
        guard var text = message["url"] as? String, var url = Self.playable(text)
        else { return reject("only http(s) urls and downloaded files play") }
        let headers = (message["headers"] as? [String: Any] ?? [:]).compactMapValues { $0 as? String }
        let startMs = JSON.number(message["startMs"]) ?? 0
        let mode = message["subtitleMode"] as? String ?? "default"

        var options = LoadOptions()
        options.httpHeaders = headers
        options.isLive = JSON.flag(message["live"]) ?? false
        // An origin that answers byte ranges with other bytes, as IPTV catch-up archives do, is
        // read straight through from its start, its length taken from the server (AE#958).
        let sequential = JSON.flag(message["sequential"]) == true && !options.isLive
        let length = JSON.number(message["durationMs"]).flatMap { $0 > 0 ? $0 / 1000 : nil }
        if let shifted = JSON.number(message["archiveOffsetS"]), archive != nil {
            // A reopen of the same archive from a later minute.
            archiveOffset = shifted
        } else {
            // Known by its address alone, as on the Apple TV: what's done for it as a catch-up waits for it to be
            // read straight through (`readsStraight`), which the page, a reload or the engine itself can decide.
            archive = options.isLive ? nil : CatchUpArchive(text, length: length)
            archiveOffset = 0
            if sequential || archive != nil {
                AppLog.info("player", "catch-up address \(CatchUpArchive.describe(text)): \(archive == nil ? "not seekable" : "seekable by minute")")
            }
            // Read straight through, a place to start from is reached by asking for the archive from that minute.
            if let archive, sequential, startMs > 0 {
                archiveOffset = archive.offset(for: startMs / 1000)
                if archiveOffset > 0, let shifted = Self.playable(archive.address(from: archiveOffset)) {
                    text = archive.address(from: archiveOffset)
                    url = shifted
                } else {
                    archiveOffset = 0
                }
            }
        }
        if sequential {
            options.sequentialOrigin = true
            // A catch-up read straight through keeps a minute ahead: the engine reports a break as the read fails,
            // up to what it holds ahead of the playhead, and each time the archive is asked for again it reads
            // its minute from the start, so a short read-ahead keeps both the re-read and a skip past a damaged
            // stretch small. An IPTV archive is a few Mbit/s, so a minute still rides out an ordinary hiccup.
            // As on the Apple TV.
            if archive != nil { options.forwardBufferSegments = Self.catchUpWindowSegments }
            // What this address sends: a catch-up's minutes from where it starts, else the page's length.
            options.declaredDurationSeconds = (archive?.length ?? length).map { max($0 - archiveOffset, 1) }
        }
        if !reopen {
            // A video the page loads: what the last one kept goes.
            pageURL = message["url"] as? String
            addedSubtitles = []
            nextAddedPageID = AetherEngine.externalSubtitleTrackIDBase
            pageAudio = nil
            pageAudioLanguage = nil
            pageSubtitle = nil
            pageHeardLoaded = false
            catchUpRecovery = nil
            catchUpPlayed = false
            catchUpBreaks = 0
            catchUpSkippedMinutes = 0
            catchUpBreakLog = []
            pageLength = length
            foundStraight = false
            shownSeconds = startMs / 1000
            // A catch-up started partway lands on its place too, its archive asked for from that minute.
            let within = startMs / 1000 - archiveOffset
            landWithin = archive != nil && sequential && within > 1 ? within : nil
        }
        options.preferredAudioLanguages = JSON.strings(message["audioLanguages"])
        options.audioShaping = shaping
        // ASS and SSA events keep their markup, for libass to draw them as styled.
        options.preserveASSMarkup = true
        // TrueHD Atmos and DTS:X with their heights, which iOS plays as Spatial Audio (OS 26 and later), with
        // the page's TrueHD Atmos and DTS:X heights switch on and Channels on Automatic: a channel cap shapes the
        // sound, which the engine would put ahead of the render anyway.
        if objectAudio && shaping.maxChannels == nil { options.objectAudioRendering = .render(.l714) }
        // The page's Dolby Vision switch: off plays Dolby Vision as its HDR10 / HLG base layer. Profile 5 has
        // no base layer and keeps Dolby Vision either way.
        if !dolbyVision { options.dolbyVisionHandling = .baseLayerOnly }
        // The page's Dolby Vision profile 7 FEL switch: the engine folds a full enhancement layer into the
        // 8.1 RPU's curves by default with DolbyVisionFelCurves built in, so it's turned off here unless
        // both switches are on.
        options.foldsDolbyVisionFEL = dolbyVision && dolbyVisionFel
        // The page's Hardware decoding switch, for video that shows artefacts or stays black: off decodes in
        // software on the engine's software player, as on the Apple TV.
        if !hardwareDecoding { options.preferredDecodePath = .software }
        // Anime upscaling: the page asks for it on a title it knows is anime, with its setting on. A trailer
        // stays as it is.
        let trailer = JSON.flag(message["trailer"]) == true
        options.upscalesLowResolutionVideo = upscaling && !trailer
        options.upscaleScaler = .lineArt
        // AV1, VP9, VC-1 and the rest the device decodes itself reach an AirPlay TV as sound alone;
        // with this, they're re-encoded with the hardware encoder so the picture goes too.
        options.transcodesVideoForAirPlayReceiver = true
        // Forced-only and none leave full subtitles off; the page picks forced ones itself.
        if mode == "default" || mode == "always" || mode == "smart" {
            options.preferredSubtitleLanguages = JSON.strings(message["subtitleLanguages"])
        }
        // A trailer AVPlayer can open plays on it as it is (`playsOnAVPlayer`), which reads the captions the
        // file carries, as on the Apple TV. The engine's remux to a playlist of its own leaves them out.
        if trailer && Self.playsOnAVPlayer(url) { options.nativeRemoteHLS = true }
        // As much of a live channel as the page's Live TV rewind asks for, from when it was tuned in, to
        // rewind and fast forward in (`liveRangeChanged`); Off keeps none, and the page shows no seek bar.
        // Bounded by the disk alone, as on the Apple TV: the engine keeps its live history within a
        // quarter of the free space, and an explicit budget lifts the 2 GiB it would also cap it at,
        // which an hour of an HD channel passes. A channel with a high bitrate, or a fuller device, keeps
        // less than it asks for, and the window shows what it holds.
        rewindsLive = options.isLive && liveRewindMinutes > 0
        if rewindsLive {
            options.dvrWindowSeconds = liveRewindMinutes * 60
            // The native route's history is the session's disk budget; the software player's, its ring's.
            options.sessionCacheByteBudget = Self.liveRewindByteBudget
            options.liveDVRByteBudget = Self.liveRewindByteBudget
        }
        // A remote HLS stream's subtitles are AVPlayer's own, which arrive after the load and which
        // the engine leaves unpicked: the first in the user's languages is picked once they do.
        nativePickLanguages = mode == "always" ? JSON.strings(message["subtitleLanguages"]) : []
        nativePickTypes = JSON.strings(message["subtitleTypes"])
        nativePicked = false

        if JSON.number(message["archiveOffsetS"]) == nil { lastLoad = message }
        dropFrames()
        // Not a catch-up's archive either: a second connection, which a panel allowing one may refuse or use to
        // break playback.
        framesAllowed = !options.isLive && !sequential && archive == nil
        generation += 1
        let current = generation
        loadTask?.cancel()
        recoveryWait?.cancel()
        recoveryWait = nil
        retryOnReturn = nil
        landing += 1
        archiveSeek = nil
        reopenedLoad = reopen
        restoringPicks = reopen
        loadedThisLoad = false
        mediaSinceReopen = false
        attemptReached = 0
        landingHold = landWithin != nil
        // Held to land, it doesn't start playing the minute's start before it.
        if landingHold { options.autoplay = false }
        loadedURL = text
        loadedHeaders = headers
        indexTask?.cancel()
        indexTask = nil
        lineWatch?.cancel()
        playingUpscaled = nil
        ended = false
        restarted = false
        lastStatus = nil
        // A reopened load keeps the seek bar's pictures: the same programme, the same places.
        if !reopen {
            thumbnails.clear()
            wantedThumbnail = nil
        }
        clearLiveRange()
        readBegan = ProcessInfo.processInfo.systemUptime
        overlay.clear()
        showVideo(true)
        mediaChanged()
        // A reopened load is the same video going on: the page sees it buffer where it was.
        state(reopen || landingHold ? ["idle": false, "buffering": true] : ["idle": false])
        AppLog.info("player", "load live=\(options.isLive) sequential=\(sequential) archive=\(archive != nil) from=\(Int(archiveOffset))s start=\(Int(startMs)) reopen=\(reopen) url=\(url.host ?? "?")")
        // A reopened load takes the page's audio pick by its stream index: the engine can't switch a straight
        // read's audio after the load. Its language goes first too, where the index isn't there.
        let audioIndex = reopen ? pageAudio.map { Int32($0) } : nil
        if reopen, let language = pageAudioLanguage, !language.isEmpty {
            options.preferredAudioLanguages = [language] + options.preferredAudioLanguages
        }

        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                // A straight read can't start partway.
                let from = startMs > 0 && !sequential ? startMs / 1000 : nil
                try await self.engine.load(url: url, startPosition: from, options: options, audioSourceStreamIndex: audioIndex)
                guard current == self.generation else { return }
                self.applyTransport()
                self.loadedThisLoad = true
                // A catch-up the engine found it can only read straight through, which can't start partway:
                // its archive from the minute the page asked to start at, landing on it.
                if !reopen, !sequential, self.foundStraight, self.archive != nil, startMs / 1000 > 1,
                   self.engine.currentTime + 1 < startMs / 1000 {
                    AppLog.info("player", "catch-up: read straight through from its start; its archive from \(Int(startMs / 1000))s instead")
                    self.reopenArchive(at: startMs / 1000)
                    return
                }
                if reopen { self.restorePicks() }
                if !reopen || !self.pageHeardLoaded {
                    self.pageHeardLoaded = true
                    self.event("loaded")
                }
                self.reopenedFrom = nil
                self.playingUpscaled = options.upscalesLowResolutionVideo
                if let within = self.landWithin {
                    // Paused at the minute's start until the read holds the place asked for.
                    self.landWithin = nil
                    self.engine.pause()
                    self.land(within: within)
                } else {
                    if self.wantsPaused { self.engine.pause() } else { self.engine.play() }
                    if reopen {
                        self.state(["buffering": self.engine.isBuffering, "paused": self.wantsPaused,
                                    "positionMs": JSON.finite((self.engine.currentTime + self.archiveOffset) * 1000)])
                    }
                }
                // A setting that changed while it loaded, after it had read it.
                self.applyUpscaling()
            } catch is CancellationError {
                // A newer load took its place.
            } catch {
                guard current == self.generation else { return }
                if self.loadSequentially() { return }
                if self.recoverCatchUp(error.localizedDescription) { return }
                self.end("error", error: error.localizedDescription)
            }
        }
    }

    /**
     * A reopened load: the page's picks as they were. Its added subtitles are added again in order, the page
     * keeping its ids for them where the engine's change (`addedSubtitles`), and its subtitle pick goes back;
     * its audio pick went in with the load. Then the page hears the tracks and picks, once. As on the Apple TV.
     */
    private func restorePicks() {
        for i in addedSubtitles.indices {
            addedSubtitles[i].engineID = engine.addExternalSubtitleTrack(addedSubtitles[i].track).id
        }
        switch pageSubtitle {
        case .track(let id)?:
            let index = engineSubtitleID(id)
            if engine.subtitleTracks.contains(where: { $0.id == index }) { engine.selectSubtitleTrack(index: index) }
        case .off?:
            engine.clearSubtitle()
        case nil:
            break
        }
        if let audio = pageAudio, engine.activeAudioTrackIndex != audio {
            AppLog.info("player", "reopened: the page's audio track \(audio) came back as \(engine.activeAudioTrackIndex.map(String.init) ?? "none")")
        }
        AppLog.info("player", "reopened: \(addedSubtitles.count) added subtitles again")
        restoringPicks = false
        sendTracks()
        state(["subtitle": JSON.id(engine.activeSubtitleTrackIndex.map { pageSubtitleID($0) }),
               "audio": JSON.id(engine.activeAudioTrackIndex)])
    }

    /// The engine's id for a subtitle the page knows by `id`: an added one's now, the file's own as they are.
    private func engineSubtitleID(_ id: Int) -> Int {
        addedSubtitles.first { $0.pageID == id }?.engineID ?? id
    }

    /// The id the page knows the engine's subtitle `id` by.
    private func pageSubtitleID(_ id: Int) -> Int {
        addedSubtitles.first { $0.engineID == id }?.pageID ?? id
    }

    /**
     * The subtitle overlay's clock. An added subtitle runs on the programme's time, which a catch-up's archive
     * from a later minute starts after (`archiveOffset`); the file's own tracks run on its stream's, as the
     * engine's clock does. `active` is the track being picked, which the engine hasn't stored yet when its
     * sink runs. As on the Apple TV.
     */
    private func setOverlayTime(_ seconds: Double, active: Int?? = nil) {
        let index = active ?? engine.activeSubtitleTrackIndex
        let external = index.map { $0 >= AetherEngine.externalSubtitleTrackIDBase } ?? false
        overlay.setTime(seconds + (external ? archiveOffset : 0))
    }

    /// Whether the line-art scaler runs, as the page's player settings last said. A change while a
    /// title plays rebuilds it where it is, which the engine does without starting it over.
    private var upscaling = false
    /// What the title playing was loaded or last rebuilt with; nil until a load finishes.
    private var playingUpscaled: Bool?

    private func setUpscaling(_ on: Bool) {
        upscaling = on
        applyUpscaling()
    }

    /// Brings the title playing in line with the setting. One still loading catches up once it has.
    private func applyUpscaling() {
        guard let current = playingUpscaled, current != upscaling else { return }
        let on = upscaling
        playingUpscaled = on
        // The engine's reload where it is can't pick up a straight read partway: a catch-up's archive again
        // from here, which reads the setting afresh.
        if catchUpReadsStraight { return reopenArchive(at: shownSeconds) }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.engine.reloadAtCurrentPosition { $0.upscalesLowResolutionVideo = on; $0.upscaleScaler = .lineArt }
            } catch {
                AppLog.warn("player", "upscaling not changed: \(error)")
            }
        }
    }

    /// The file's own subtitle tracks' lines, by the page's track id, read from the container's index.
    /// Only where the index's tracks match the engine's own, in number and in picture or text, so a
    /// track's lines are never another's. Ported from the 9pbpsvr6f9-alt/aiostreams-ios fork.
    private func subtitleTimelines() async -> [String: [[String: Double]]]? {
        // A source read straight through, as a catch-up's archive is, isn't read a second time: it has no index
        // (MPEG-TS), and a panel allowing one connection may refuse the second or use it to break playback.
        guard archive == nil, JSON.flag(lastLoad?["sequential"]) != true else { return nil }
        guard let text = loadedURL, let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        let current = generation
        if indexTask == nil {
            let headers = loadedHeaders
            indexTask = Task {
                do { return try await SubtitleIndex.read(url: url, headers: headers) } catch {
                    AppLog.info("subtitles", "no subtitle index: \(error)")
                    return nil
                }
            }
        }
        guard let timelines = await indexTask?.value, !timelines.isEmpty, current == generation else { return nil }
        var own = engine.subtitleTracks.filter { !$0.isExternal }.sorted { $0.id < $1.id }
        // The page can ask before the engine has published its tracks.
        for _ in 0..<20 where own.isEmpty {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, current == generation else { return nil }
            own = engine.subtitleTracks.filter { !$0.isExternal }.sorted { $0.id < $1.id }
        }
        let pictureCodecs = ["pgssub", "dvdsub", "dvbsub", "hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle"]
        guard own.count == timelines.count,
              zip(own, timelines).allSatisfy({ pictureCodecs.contains($0.codec.lowercased()) == $1.isPicture }) else { return nil }
        return Dictionary(uniqueKeysWithValues: zip(own, timelines).map { track, timeline in
            (String(track.id), timeline.lines.map { ["startMs": $0.start, "endMs": $0.end] })
        })
    }

    /**
     * A live channel's rewind window, for the page's seek bar over it, in whole seconds on the position's
     * axis. Sent as it changes; none while it's empty, which is also when AVPlayer reads a playlist with
     * no window of its own, nor for a channel loaded with the page's Live TV rewind Off (`rewindsLive`).
     */
    private func liveRangeChanged(_ range: ClosedRange<Double>?) {
        guard loadedURL != nil, !ended, engine.isLive else { return }
        let next = range.flatMap { r -> (start: Int, end: Int)? in
            guard rewindsLive, r.lowerBound.isFinite, r.upperBound.isFinite else { return nil }
            let start = Int(r.lowerBound.rounded(.up)), end = Int(r.upperBound.rounded(.down))
            // A second is enough, so the seek bar is there as soon as the channel is (as on the Apple TV).
            return end - start >= 1 ? (start, end) : nil
        }
        guard next?.start != lastLiveRange?.start || next?.end != lastLiveRange?.end else { return }
        let had = lastLiveRange != nil
        lastLiveRange = next
        if let next {
            state(["liveRange": ["startMs": Double(next.start) * 1000, "endMs": Double(next.end) * 1000]])
        } else if had {
            state(["liveRange": NSNull()])
        }
    }

    /// The page's seek bar runs over a channel's window, which goes with it.
    private func clearLiveRange() {
        guard lastLiveRange != nil else { return }
        lastLiveRange = nil
        state(["liveRange": NSNull()])
    }

    private func dropFrames() {
        let old = frames
        frames = nil
        framesAllowed = false
        if let old { Task { await old.shutdown() } }
    }

    private func stop() {
        dropFrames()
        recoveryWait?.cancel()
        recoveryWait = nil
        retryOnReturn = nil
        landing += 1
        archiveSeek = nil
        landWithin = nil
        landingHold = false
        reopenedLoad = false
        restoringPicks = false
        catchUpRecovery = nil
        pageURL = nil
        playingUpscaled = nil
        loadedHeaders = [:]
        indexTask?.cancel()
        indexTask = nil
        lineWatch?.cancel()
        generation += 1
        loadTask?.cancel()
        loadTask = nil
        loadedURL = nil
        engine.stop()
        overlay.clear()
        thumbnails.clear()
        clearLiveRange()
        showVideo(false)
        mediaChanged()
        state(["idle": true])
    }

    private func applyTransport() {
        engine.volume = muted ? 0 : Float(min(max(volume, 0), 1))
        if speed != 1 { engine.setRate(Float(speed)) }
    }

    private func change(_ message: [String: Any]) {
        var echo: [String: Any] = [:]
        if let paused = JSON.flag(message["paused"]) {
            wantsPaused = paused
            // Held to land, the load plays or stays paused as it lands (`endLandingHold`).
            if loadedURL != nil, engine.isSessionReady, !holding {
                paused ? engine.pause() : engine.play()
            } else {
                echo["paused"] = paused
            }
        }
        if let value = JSON.number(message["volume"]) {
            volume = value
            echo["volume"] = value
        }
        if let value = JSON.flag(message["muted"]) {
            muted = value
            echo["muted"] = value
        }
        if message["volume"] != nil || message["muted"] != nil {
            engine.volume = muted ? 0 : Float(min(max(volume, 0), 1))
        }
        if let value = JSON.number(message["speed"]), value > 0 {
            speed = value
            engine.setRate(Float(value))
            echo["speed"] = value
        }
        if let audio = message["audio"] as? String, let id = Int(audio) {
            pageAudioLanguage = engine.audioTracks.first { $0.id == id }?.language
                ?? (pageAudio == id ? pageAudioLanguage : nil)
            pageAudio = id
            if catchUpReadsStraight {
                // A catch-up read straight through: the engine can't switch its audio, which would read it
                // again from its start, so its archive is asked for again where it is with the track picked.
                // A retry waiting takes the pick with it. As on the Apple TV.
                if recoveryWait == nil, !(loadedThisLoad && engine.activeAudioTrackIndex == id) {
                    AppLog.info("player", "catch-up: audio track \(id) picked; its archive again from \(Int(shownSeconds))s with it")
                    catchUpRecovery = nil
                    reopenArchive(at: shownSeconds)
                }
            } else {
                engine.selectAudioTrack(index: id)
            }
        }
        if let subtitle = message["subtitle"] {
            if subtitle is NSNull {
                pageSubtitle = .off
                engine.clearSubtitle()
            } else if let text = subtitle as? String, let id = Int(text) {
                pageSubtitle = .track(id)
                engine.selectSubtitleTrack(index: engineSubtitleID(id))
            }
        }
        if let delay = JSON.number(message["subtitleDelayMs"]) {
            overlay.delay = delay / 1000
        }
        if !echo.isEmpty { state(echo) }
    }

    private func addSubtitle(_ message: [String: Any]) {
        guard let text = message["url"] as? String, let url = Self.playable(text)
        else { return reject("only http(s) and downloaded subtitles load") }
        if let replace = JSON.number(message["replace"]).map({ Int($0) }) {
            engine.removeExternalSubtitleTrack(id: engineSubtitleID(replace))
            addedSubtitles.removeAll { $0.pageID == replace }
        }
        let language = (message["language"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let external = ExternalSubtitleTrack(
            url: url,
            name: message["title"] as? String,
            language: language,
            // The media's headers belong to its own server, not the subtitles'.
            httpHeaders: [:]
        )
        added(external, url: text)
    }

    /// A subtitle the page added: kept, to be added again after a reopened load, and picked.
    private func added(_ external: ExternalSubtitleTrack, url: String?) {
        let track = engine.addExternalSubtitleTrack(external)
        let pageID = nextAddedPageID
        nextAddedPageID += 1
        addedSubtitles.append(AddedSubtitle(pageID: pageID, engineID: track.id, track: external, url: url))
        pageSubtitle = .track(pageID)
        engine.selectSubtitleTrack(index: track.id)
        // Put back with the rest once a reopened load has loaded (`restorePicks`).
        if !restoringPicks { sendTracks() }
    }

    /// The page never names a path to open, so a file it adds is written here first.
    private func addSubtitleFile(_ message: [String: Any]) {
        guard let name = message["name"] as? String else { return reject("subtitle file without a name") }
        let ext = (name as NSString).pathExtension.lowercased()
        guard ["srt", "vtt", "ass", "ssa", "sub", "sup"].contains(ext) else { return reject("\(name) is not a subtitle file") }
        guard let data = Data(base64Encoded: message["data"] as? String ?? "", options: .ignoreUnknownCharacters) else {
            return reject("\(name) could not be read")
        }
        guard data.count <= 10 << 20 else { return reject("\(name) is too big") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("subtitles", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        subtitleFiles += 1
        let file = folder.appendingPathComponent("\(subtitleFiles).\(ext)")
        do {
            try data.write(to: file)
        } catch {
            return reject("\(name) could not be saved")
        }
        added(ExternalSubtitleTrack(
            url: file,
            name: String(name.prefix(200)),
            formatHint: ext
        ), url: nil)
    }

    private func style(_ message: [String: Any]) {
        let gravity: AVLayerVideoGravity
        switch message["fit"] as? String {
        case "crop": gravity = .resizeAspectFill
        case "stretch": gravity = .resize
        default: gravity = .resizeAspect
        }
        // The page sends its style every frame while the controls lift the subtitles.
        if overlay.gravity != gravity {
            engine.videoGravity = gravity
            overlay.gravity = gravity
        }
        if let look = message["subtitles"] as? [String: Any] {
            var next = SubtitleLook(json: look)
            // The font file the page keeps (Settings > Subtitles > Font file), by the family it registered as.
            if let file = look["fontFile"] as? String, !file.isEmpty, let family = SubtitleFont.shared.family {
                next.fontFamily = family
            }
            if next != overlay.look { overlay.look = next }
        }
    }

    private func thumbnail(_ message: [String: Any]) {
        guard let url = message["url"] as? String else { return }
        // Without a position the page only readies the file, which the engine already has open.
        guard let positionMs = JSON.number(message["positionMs"]) else { return }
        // By the address the page asked for: a catch-up reads others of the same programme (`loadedURL`).
        guard url == pageURL else {
            send(["type": "player-thumbnail", "url": url, "src": NSNull()])
            return
        }
        wantedThumbnail = (url, positionMs)
        pumpThumbnails()
    }

    /// One keyframe at a time, always the latest one wanted.
    private func pumpThumbnails() {
        guard !thumbnailBusy, let wanted = wantedThumbnail else { return }
        wantedThumbnail = nil
        thumbnailBusy = true
        let current = generation
        Task { [weak self] in
            guard let self else { return }
            // The engine's position, which a catch-up archive opened partway starts from. A place before where
            // the address now playing starts isn't in what it holds: no picture, rather than its start's.
            let local = wanted.positionMs / 1000 - self.archiveOffset
            let seconds = max(local, 0)
            var image: CGImage?
            if local >= 0 || self.archive == nil {
                image = await self.engine.scrubThumbnail(atSeconds: seconds, maxWidth: 320)
            }
            // Not held yet: from the source itself, over a reader of its own.
            if image == nil, current == self.generation, self.framesAllowed {
                if self.frames == nil { self.frames = self.engine.makeFrameExtractor() }
                image = await self.frames?.thumbnail(at: seconds, maxWidth: 320)
            }
            self.thumbnailBusy = false
            if current == self.generation, let image,
               let jpeg = UIImage(cgImage: image).jpegData(compressionQuality: 0.7) {
                self.thumbnailCount += 1
                let path = "/thumbnail/\(self.thumbnailCount).jpg"
                self.thumbnails.put(path, jpeg)
                self.send(["type": "player-thumbnail", "url": wanted.url, "positionMs": wanted.positionMs, "src": path])
            }
            self.pumpThumbnails()
        }
    }

    var diagnostics: String {
        [
            "Engine: \(AppInfo.player)",
            "State: \(engine.state)",
            "Route: \(engine.videoRoute.rawValue)",
            "Audio: \(engine.audioDelivery.rawValue) \(engine.activeAudioDecoder ?? "")",
            // Whether Dialogue boost, Night mode, the channel cap and binaural reach the sound.
            "Audio shaping: \(shaping.summary) (\(engine.audioShapingState))",
            "Video: \(engine.sourceVideoCodecName ?? "?") \(engine.sourceVideoWidth)x\(engine.sourceVideoHeight) \(engine.videoFormat)",
            "Decoder: \(engine.activeVideoDecoder ?? "?")",
        ].joined(separator: "\n") + catchUpDiagnostics
    }

    /// A catch-up's breaks, the minutes skipped and the last few, newest last; nothing for a video without.
    private var catchUpDiagnostics: String {
        guard catchUpBreaks > 0 else { return "" }
        return (["", "Catch-up breaks: \(catchUpBreaks), \(catchUpSkippedMinutes) minutes skipped; last \(catchUpBreakLog.count), newest last:"]
            + catchUpBreakLog.map { "  " + $0 }).joined(separator: "\n")
    }
}
