import AetherEngineFeatures
import SwiftUI

// The web app's player as a TV shows it: the title over the top, a purple progress bar with
// chapter marks, and a row of controls, which hide while the video plays. Hidden, the remote
// drives playback itself; shown, its buttons and the bar take focus.

struct PlayerScreen: View {
    let request: PlayRequest
    /// A player opened again from Picture in Picture, which carries on as it was.
    var existing: PlayerModel?
    let close: () -> Void
    /// Lists an episode's versions, for one whose next episode has none that carries on.
    var listVersions: (Item) -> Void = { _ in }

    @EnvironmentObject private var session: Session
    @EnvironmentObject private var prefs: Preferences
    @State private var model: PlayerModel?
    /// The episode a version is being found for, to play on in.
    @State private var finding: Item?

    var body: some View {
        Group {
            if let model {
                PlayerChrome(model: model, close: finish, playNext: { next in Task { await playOn(next) } }, finding: finding,
                             leave: close, changeChannel: { step in Task { await changeChannel(step) } })
                    // A new title starts the controls over.
                    .id(model.request.id)
            } else {
                Color.black
            }
        }
        .ignoresSafeArea()
        .overlay(alignment: .bottom) {
            if let finding {
                HStack(spacing: Theme.px(12)) {
                    ProgressView()
                    Text(L("Finding a version of %@…", "\(finding.displayTitle)")).font(Theme.font(Theme.base, .medium))
                }
                .padding(.horizontal, Theme.px(20))
                .padding(.vertical, Theme.px(12))
                .background(Capsule().fill(Color(white: 17 / 255).opacity(0.95)))
                .padding(.bottom, Theme.px(40))
            }
        }
        // The party stopped this title, or moved on: its player closes.
        .onReceive(PartyFollow.shared.$bound) { bound in
            if let entry = model?.request.partyEntry, bound != entry {
                model?.stop()
                close()
            }
        }
        .task {
            guard model == nil else { return }
            if let existing {
                model = existing
                TVPictureInPicture.shared.restored()
            } else {
                await start(request)
            }
        }
    }

    private func start(_ request: PlayRequest) async {
        guard let client = session.client else { return }
        // A title in Picture in Picture gives way to this one.
        TVPictureInPicture.shared.stop()
        // The show's pick, as the web app keeps it, over the account's rules.
        if let userId = session.userId { await ShowPicks.shared.load(client: client, userId: userId) }
        let base = prefs.trackRules(audioLanguages: request.audioLanguages)
        let tracks = request.isTrailer ? base
            : ShowPicks.shared.rules(base, for: request.item, rememberAudio: prefs.rememberAudio, rememberSubtitles: prefs.rememberSubtitles)
        let player = PlayerModel(
            request: request,
            client: client,
            tracks: tracks,
            baseTracks: base,
            remember: (prefs.rememberAudio, prefs.rememberSubtitles),
            audioShaping: prefs.audioShaping,
            lossless: prefs.losslessAudio,
            audioDelay: Double(prefs.audioDelayMs) / 1000,
            subtitleDelay: Double(prefs.subtitleDelayMs) / 1000,
            liveDisplay: (prefs.liveMatchFrameRate, prefs.liveMatchDynamicRange),
            look: prefs.subtitleLook,
            speakers: prefs.speakers,
            animeUpscaling: prefs.animeUpscaling,
            toneMapNits: prefs.toneMapNits,
            dualLayerDolbyVision: prefs.dualLayerDolbyVision,
            userId: session.userId,
            rules: prefs.playerRules
        )
        player.scrubPreviews = prefs.seekPreviews
        model = player
        player.start()
    }

    /// Plays the next episode here, in the version that carries on from this one: the same binge
    /// group, else the only or first one where allowed. Without one, its versions are listed.
    private func playOn(_ next: Item) async {
        guard finding == nil, let current = model, let client = session.client, let userId = session.userId else { return }
        finding = next
        defer { finding = nil }
        let info = try? await client.playbackInfo(userId: userId, itemId: next.id)
        let sources = (info?.mediaSources ?? []).filter { $0.aiostreams?.ytId == nil }
        let group = current.request.source.aiostreams?.bingeGroup
        let carried = group.flatMap { group in sources.first { $0.aiostreams?.bingeGroup == group } }
            ?? (sources.count == 1 || prefs.nextFallbackFirst ? sources.first : nil)
        guard let source = carried else {
            listVersions(next)
            finish()
            return
        }
        // Named again, the version brings its subtitles from the configuration's subtitle addons.
        var chosen = source
        var playSession = info?.playSessionId
        if let named = try? await client.playbackInfo(userId: userId, itemId: next.id, sourceId: source.ownId),
           let match = named.mediaSources?.first(where: { $0.ownId == source.ownId }) ?? named.mediaSources?.first {
            chosen = match
            playSession = named.playSessionId ?? playSession
        }
        LastVersions.set(next.id, chosen)
        current.stop()
        let startMs = next.userData?.played == true ? nil : next.resumeMs
        // From a playlist, the rest of it carries on after.
        let rest = Array(current.request.queue.drop { $0.id != next.id }.dropFirst())
        await start(PlayRequest(item: next, source: chosen, playSessionId: playSession, startMs: startMs, queue: rest))
    }

    private func finish() {
        // Leaving a watch party's title sits it out, staying in the party.
        if let entry = model?.request.partyEntry { PartyFollow.shared.leftPlayer(entry) }
        model?.stop()
        close()
    }

    /// The next or previous channel, from up or down on a channel's video, in the guide's order.
    private func changeChannel(_ step: Int) async {
        guard let current = model, current.request.item.isChannel, finding == nil,
              let client = session.client, let userId = session.userId else { return }
        let list: ItemsResult? = try? await client.get("/LiveTv/Channels", [
            "userId": userId, "SortBy": "SortName", "AddCurrentProgram": "false", "EnableImages": "false",
        ])
        let channels = list?.items ?? []
        guard let index = channels.firstIndex(where: { $0.id == current.request.item.id }), channels.count > 1 else { return }
        let next = channels[(index + step + channels.count) % channels.count]
        finding = next
        defer { finding = nil }
        guard let info = try? await client.playbackInfo(userId: userId, itemId: next.id),
              var source = info.mediaSources?.first else { return }
        var playSession = info.playSessionId
        // Named, as when a channel is chosen from Live TV, for its stream in full.
        if let named = try? await client.playbackInfo(userId: userId, itemId: next.id, sourceId: source.ownId, addonSubtitles: true),
           let match = named.mediaSources?.first(where: { $0.ownId == source.ownId }) ?? named.mediaSources?.first {
            source = match
            playSession = named.playSessionId ?? playSession
        }
        RecentChannels.note(next.id)
        current.stop()
        await start(PlayRequest(item: next, source: source, playSessionId: playSession, startMs: nil))
    }
}

/// Episodes played on by themselves since anyone last pressed anything, for "Are you still watching?".
@MainActor
enum UnattendedPlays {
    static var count = 0
}

private enum PlayerFocus: Hashable {
    case surface, bar, play, back, forward, tracks, audio, chapters, speed, fit, skip, next, keepWatching, stop, sync, episodes, stats, pip
}

private enum PlayerPanel: Hashable {
    case tracks, audio, chapters, speed, sync, episodes
}

private struct PlayerChrome: View {
    @ObservedObject var model: PlayerModel
    let close: () -> Void
    let playNext: (Item) -> Void
    let finding: Item?
    /// Closes the player's screen with the video still going, for Picture in Picture.
    var leave: () -> Void = {}
    /// Up or down on a channel's video: the next or previous channel.
    var changeChannel: (Int) -> Void = { _ in }
    /// The stats over the video's corner.
    @State private var stats = false

    @EnvironmentObject private var session: Session
    @EnvironmentObject private var prefs: Preferences
    /// The segment a skip button is offered for.
    @State private var offer: MediaSegment?
    /// The first seconds of an offered segment, when its button shows over hidden controls.
    @State private var offerFresh = false
    @State private var freshTask: Task<Void, Never>?
    /// "Skipped intro", after a skip the settings made.
    @State private var notice: String?
    /// The brief icon a pause, play or skip shows while the controls stay hidden, as the web app's.
    @State private var glance: String?
    @State private var glanceTask: Task<Void, Never>?
    @State private var noticeTask: Task<Void, Never>?
    /// Back hid the up next offer; seeking back before it brings it back.
    @State private var upNextDismissed = false
    @State private var askingStill = false
    @State private var countdownLeft: Double = 15
    @State private var playingOn = false

    @State private var shown = true
    @State private var panel: PlayerPanel?
    @State private var hideTask: Task<Void, Never>?
    @State private var controlsTop: CGFloat?

    /// The share of the screen under the top of the controls, with a little room above them.
    private var liftShare: Double {
        guard let controlsTop else { return 0 }
        let height = UIScreen.main.bounds.height
        return height > 0 ? Double(1 - (controlsTop - Theme.px(8)) / height) : 0
    }
    @FocusState private var focus: PlayerFocus?
    /// A hold the press watcher reported, which only its letting go ends.
    @State private var pressHeld = false
    /// The last few left or right moves, which come quickly over and over while a direction is held.
    @State private var lastMove: (direction: Int, at: Date, count: Int)?
    /// A swipe along the bar in progress, or just finished.
    @State private var swiping = false
    @State private var swipeSettled: Task<Void, Never>?

    private var canScrub: Bool {
        !model.isLive && panel == nil && model.failure == nil && (!shown || focus == .bar || focus == .surface)
    }

    /// A move left or right, which reads as a hold once it repeats quickly, for remotes and
    /// directions that repeat their move while held. Returns whether it went to a scrub.
    private func moved(_ direction: Int) -> Bool {
        if pressHeld || swiping { return true }
        // Clicks while scrubbing by clicks change its speed, as fast forward does in Apple's player.
        if model.clickScrubbing {
            model.stepScrub(direction)
            return true
        }
        let now = Date()
        var count = 1
        if let last = lastMove, last.direction == direction, now.timeIntervalSince(last.at) < 0.4 {
            count = last.count + 1
        }
        lastMove = (direction, now, count)
        guard count >= 3, canScrub else { return false }
        lastMove = nil
        model.stepScrub(direction)
        // The timeline shows what the scrub picks, which waits there for Select.
        if !shown { reveal(.bar) }
        return true
    }

    var body: some View {
        ZStack {
            VideoSurface(model: model).ignoresSafeArea()

            // Holding left or right scrubs, while the controls are hidden or the bar has focus.
            PressHold(
                begin: { direction in
                    guard canScrub else { return false }
                    pressHeld = true
                    model.startScrub(direction)
                    reveal(.bar)
                    return true
                },
                end: {
                    pressHeld = false
                    model.endScrub()
                    wake()
                }
            )
            .frame(width: 0, height: 0)

            // Holding Select on the video plays faster (Held speed) until it's let go.
            PressHold(
                presses: [.select],
                begin: { _ in
                    guard !shown, panel == nil, !model.isLive, !model.paused, model.failure == nil else { return false }
                    model.hold(prefs.holdRate)
                    return true
                },
                end: { model.hold(nil) },
                // One click of Select plays or pauses, as Apple's player does: on the video, where it
                // also shows the controls on the timeline, and on the timeline. Caught here, by the
                // press itself, rather than by tap gestures, which can miss a click.
                tap: { _ in
                    guard panel == nil else { return }
                    if !shown, focus == .surface || focus == nil {
                        input()
                        model.togglePause()
                        reveal(model.isLive ? .play : .bar)
                    } else if shown, focus == .bar {
                        if model.pending { return goToPicked() }
                        input()
                        model.togglePause()
                        wake()
                    }
                }
            )
            .frame(width: 0, height: 0)

            // Swiping across the remote while paused, with the bar focused, slides along it.
            SwipeScrub(
                begin: {
                    guard !model.isLive, model.paused, shown, focus == .bar, panel == nil, model.failure == nil,
                          !model.scrubbing else { return false }
                    swiping = true
                    swipeSettled?.cancel()
                    model.startSwipe()
                    return true
                },
                change: { model.swipe($0) },
                end: {
                    model.endSwipe()
                    // The focus engine's own moves from the swipe can trail it; those aren't skips.
                    swipeSettled = Task {
                        try? await Task.sleep(for: .milliseconds(300))
                        if !Task.isCancelled { swiping = false }
                    }
                    wake()
                }
            )
            .frame(width: 0, height: 0)

            // Takes the remote while the controls are hidden. Its Select is caught below with the
            // timeline's, by the press watcher, which a tap gesture on a focusable view could miss.
            Button {} label: {
                Color.clear.contentShape(Rectangle())
            }
                .buttonStyle(SurfaceStyle())
                .disabled(shown || panel != nil)
                .focused($focus, equals: .surface)
                .onMoveCommand { direction in
                    input()
                    switch direction {
                    // Live, there's nothing to skip through: a press only shows the controls.
                    case .left where model.isLive, .right where model.isLive: reveal(.play)
                    // The controls stay hidden, as the web app now leaves them: a brief icon says what happened.
                    case .left: if !moved(-1) { model.skip(-step); flash(Self.skipSymbol(back: true, seconds: Int(step))) }
                    case .right: if !moved(1) { model.skip(step); flash(Self.skipSymbol(back: false, seconds: Int(step))) }
                    // On a channel, up and down change channel, as a TV's remote does.
                    case .up where model.request.item.isChannel: changeChannel(-1)
                    case .down where model.request.item.isChannel: changeChannel(1)
                    default: reveal(model.isLive ? .play : .bar)
                    }
                }

            if let rate = model.heldRate {
                Label(L("%@×", rate.formatted(.number.precision(.fractionLength(0...1)).locale(AppLanguage.locale))),
                      systemImage: "forward.fill")
                    .font(Theme.font(Theme.lg, .semibold))
                    .padding(.horizontal, Theme.px(18))
                    .padding(.vertical, Theme.px(10))
                    .background(Capsule().fill(.black.opacity(0.6)))
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.top, Theme.px(48))
            }
            if model.party != nil { PartyToasts() }
            if stats {
                StatsOverlay(engine: model.engine)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(Theme.px(48))
                    .allowsHitTesting(false)
            }

            if model.waiting && model.failure == nil {
                ProgressView().scaleEffect(1.6)
            }
            if let failure = model.failure { failureCard(failure) }

            if shown {
                VStack(spacing: 0) {
                    topBar
                    Spacer()
                    bottomBar
                }
                .transition(.opacity)
            }

            if let panel {
                HStack {
                    Spacer()
                    PlayerPanelView(model: model, panel: panel, play: { episode in
                        closePanel()
                        input()
                        playNext(episode)
                    }) { closePanel() }
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }

            if let glance, !shown, panel == nil {
                Image(systemName: glance)
                    .font(.system(size: Theme.px(40), weight: .semibold))
                    .frame(width: Theme.px(96), height: Theme.px(96))
                    .background(Circle().fill(.black.opacity(0.55)))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    .allowsHitTesting(false)
            }

            if panel == nil && model.failure == nil {
                VStack(alignment: .trailing, spacing: Theme.px(12)) {
                    if let notice {
                        Text(notice)
                            .font(Theme.font(Theme.sm, .medium))
                            .padding(.horizontal, Theme.px(14))
                            .padding(.vertical, Theme.px(8))
                            .background(Capsule().fill(.black.opacity(0.7)))
                            .transition(.opacity)
                    }
                    if askingStill {
                        stillWatchingCard
                    } else if upNextShown, let next = model.nextEpisode {
                        upNextCard(next)
                    } else if skipShown, let offer {
                        Button { skip(offer) } label: {
                            Label(skipLabel(offer.type), systemImage: "forward.end.fill")
                        }
                        .buttonStyle(SkipStyle())
                        .focused($focus, equals: .skip)
                        .transition(.opacity)
                    }
                }
                // Its own focus section, no bigger than what it shows.
                .focusSection()
                .padding(.trailing, Theme.px(40))
                .padding(.bottom, shown ? Theme.px(150) : Theme.px(48))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
        .font(Theme.font(Theme.base))
        .foregroundStyle(.white)
        .animation(.easeOut(duration: 0.2), value: shown)
        .animation(.easeOut(duration: 0.2), value: panel)
        .onPlayPauseCommand {
            if model.pending { return goToPicked() }
            input(); model.togglePause(); wake()
        }
        .onExitCommand {
            if askingStill { close() }
            else if panel != nil { closePanel() }
            // A place picked on the timeline is left, and the video stays where it is.
            else if model.pending { model.cancelPending(); wake() }
            else if upNextShown && (focus == .next || !shown) {
                upNextDismissed = true
                focus = shown ? .play : .surface
            } else if skipShown && focus == .skip && !shown {
                offerFresh = false
                focus = .surface
            }
            else if shown && model.failure == nil { hide() }
            else { close() }
        }
        .onAppear { focus = model.isLive ? .play : .bar; wake() }
        // Another device's remote: the player takes what plays here, the pages the rest.
        .onAppear { ServerEvents.shared.playerHandler = remote }
        .onDisappear { ServerEvents.shared.playerHandler = nil }
        .onChange(of: focus) { _, _ in if shown { wake() } }
        // The subtitles rise over the controls while they show, and settle back as they hide.
        .onChange(of: shown) { _, shown in model.liftSubtitles(shown ? liftShare : 0) }
        // At the end, the next episode plays on where Jellyfin's autoplay is on.
        .onChange(of: model.finished) { _, done in
            guard done else { return }
            // In a watch party, the group moves on to its next title, or stops.
            if let entry = model.request.partyEntry, model.party != nil {
                WatchParty.shared.request(["type": "NextItem", "playlistItemId": entry])
                return
            }
            if model.nextEpisode != nil && prefs.autoplayNext { playOn(auto: true) } else { close() }
        }
        .onChange(of: inside?.id) { _, _ in enter(inside) }
        .onChange(of: skipShown) { _, showing in
            if showing && !shown { focus = .skip }
            if !showing && focus == .skip { focus = shown ? .play : .surface }
        }
        .onChange(of: upNextShown) { _, showing in
            if showing && !shown { focus = .next }
            if !showing {
                countdownLeft = prefs.nextCountdown
                if focus == .next { focus = shown ? .play : .surface }
            }
        }
        .onChange(of: upNextDue) { _, due in if !due { upNextDismissed = false } }
        .onChange(of: askingStill) { _, asking in if asking { focus = .keepWatching } }
        .onAppear { countdownLeft = prefs.nextCountdown }
        // Counts down while the offer shows and the video plays, then plays on.
        .task(id: counting) {
            guard counting else { return }
            while countdownLeft > 0 {
                try? await Task.sleep(for: .milliseconds(250))
                if Task.isCancelled { return }
                countdownLeft = max(0, countdownLeft - 0.25)
            }
            playOn(auto: true)
        }
        .onChange(of: model.paused) { _, paused in
            // Played from elsewhere (the group, another remote): a picked place is let go.
            if !paused && model.pending { model.cancelPending() }
            if shown {
                if paused { reveal(nil) } else { wake() }
            } else {
                flash(paused ? "pause.fill" : "play.fill")
            }
        }
    }

    // MARK: Top

    private var topBar: some View {
        HStack(spacing: Theme.px(16)) {
            Image(systemName: "arrow.left").font(.system(size: Theme.px(20), weight: .medium))
            VStack(alignment: .leading, spacing: Theme.px(2)) {
                Text(model.request.item.isEpisode ? (model.request.item.seriesName ?? "") : (model.request.item.name ?? ""))
                    .font(Theme.font(17, .semibold))
                    .lineLimit(1)
                if model.request.item.isChannel, let programme = model.request.item.currentProgram?.name {
                    Text(programme)
                        .font(Theme.font(Theme.sm))
                        .foregroundStyle(Theme.gray300)
                        .lineLimit(1)
                }
                if model.request.item.isEpisode {
                    Text(model.request.item.displayTitle)
                        .font(Theme.font(Theme.sm))
                        .foregroundStyle(Theme.gray300)
                        .lineLimit(1)
                }
                // The pause screen: what it's about, while it waits.
                if model.paused && !model.isLive, let overview = model.overview, !overview.isEmpty {
                    Text(overview)
                        .font(Theme.font(Theme.base))
                        .foregroundStyle(Theme.gray200)
                        .lineLimit(4)
                        .frame(maxWidth: Theme.px(720), alignment: .leading)
                        .padding(.top, Theme.px(10))
                        .transition(.opacity)
                }
            }
            Spacer()
            // The time of day, as the web app's player shows it, with when the title ends beneath it.
            TimelineView(.periodic(from: .now, by: 30)) { context in
                VStack(alignment: .trailing, spacing: Theme.px(4)) {
                    if prefs.showClock {
                        Text(prefs.time(context.date))
                            .font(Theme.font(17, .medium))
                            .foregroundStyle(Theme.gray200)
                    }
                    if !model.isLive, model.duration > 0 {
                        let left = max(model.duration - model.position, 0) / max(model.speed, 0.1)
                        Text(L("Ends at %@", prefs.time(context.date.addingTimeInterval(left))))
                            .font(Theme.font(Theme.sm))
                            .foregroundStyle(Theme.gray400)
                    }
                }
                .monospacedDigit()
            }
        }
        .padding(.horizontal, Theme.px(32))
        .padding(.top, Theme.px(28))
        .padding(.bottom, Theme.px(48))
        .background(
            LinearGradient(colors: [.black.opacity(0.85), .clear], startPoint: .top, endPoint: .bottom)
        )
    }

    // MARK: Bottom

    private var bottomBar: some View {
        VStack(spacing: Theme.px(14)) {
            if model.isLive {
                // A live source has no timeline to move along.
                Capsule().fill(Theme.brand500).frame(height: Theme.px(4))
            } else {
            TimelineBar(model: model, focused: focus == .bar, timeLeft: prefs.showTimeLeft, clock: clock)
                // Its preview rises over the video, drawn above the row beneath.
                .zIndex(1)
                .focusable(shown && panel == nil)
                .focused($focus, equals: .bar)
                .onMoveCommand { direction in
                    input()
                    switch direction {
                    // Paused, a click moves a place to go to, which Select goes to, as Apple's
                    // player does; playing, it skips.
                    case .left: if !moved(-1) { model.paused ? model.movePending(-step) : model.skip(-step) }
                    case .right: if !moved(1) { model.paused ? model.movePending(step) : model.skip(step) }
                    case .down: if !swiping { focus = .play }
                    default: break
                    }
                    wake()
                }
            }
            HStack(spacing: Theme.px(8)) {
                Button { model.togglePause() } label: {
                    Image(systemName: model.paused ? "play.fill" : "pause.fill")
                }
                .buttonStyle(BigPlayStyle())
                .focused($focus, equals: .play)
                if model.isLive {
                    Text(L("LIVE"))
                        .font(Theme.font(Theme.sm, .bold))
                        .padding(.horizontal, Theme.px(10))
                        .padding(.vertical, Theme.px(4))
                        .background(Capsule().fill(Color.red.opacity(0.85)))
                        .padding(.leading, Theme.px(12))
                } else {
                    Button { model.skip(-step) } label: { Image(systemName: "gobackward.\(prefs.seekStep)") }
                        .buttonStyle(ControlIconStyle())
                        .focused($focus, equals: .back)
                    Button { model.skip(step) } label: { Image(systemName: "goforward.\(prefs.seekStep)") }
                        .buttonStyle(ControlIconStyle())
                        .focused($focus, equals: .forward)
                }
                Spacer()
                if model.request.item.isEpisode {
                    Button { open(.episodes) } label: { Image(systemName: "list.and.film") }
                        .buttonStyle(ControlIconStyle())
                        .focused($focus, equals: .episodes)
                }
                // Audio and subtitles each have their own button, so a long subtitle list doesn't
                // bury the audio tracks.
                Button { open(.audio) } label: { Image(systemName: "speaker.wave.2") }
                    .buttonStyle(ControlIconStyle())
                    .focused($focus, equals: .audio)
                Button { open(.tracks) } label: { Image(systemName: "captions.bubble") }
                    .buttonStyle(ControlIconStyle())
                    .focused($focus, equals: .tracks)
                if !model.isLive {
                    Button { open(.sync) } label: { Image(systemName: "timer") }
                        .buttonStyle(ControlIconStyle())
                        .focused($focus, equals: .sync)
                }
                if !model.chapters.isEmpty {
                    Button { open(.chapters) } label: { Image(systemName: "list.bullet") }
                        .buttonStyle(ControlIconStyle())
                        .focused($focus, equals: .chapters)
                }
                if !model.isLive {
                    Button { open(.speed) } label: { Image(systemName: "gauge.with.dots.needle.50percent") }
                        .buttonStyle(ControlIconStyle())
                        .focused($focus, equals: .speed)
                }
                Button {
                    let all = PlayerModel.Fit.allCases
                    model.setFit(all[(all.firstIndex(of: model.fit)! + 1) % all.count])
                } label: {
                    Image(systemName: model.fit == .fit ? "rectangle.arrowtriangle.2.outward" : model.fit == .crop ? "crop" : "arrow.left.and.right.square")
                }
                .buttonStyle(ControlIconStyle())
                .focused($focus, equals: .fit)
                Button { stats.toggle() } label: { Image(systemName: stats ? "chart.bar.fill" : "chart.bar") }
                    .buttonStyle(ControlIconStyle())
                    .focused($focus, equals: .stats)
                if TVPictureInPicture.available(model.engine) {
                    Button {
                        TVPictureInPicture.shared.start(model) { leave() }
                    } label: { Image(systemName: "pip.enter") }
                        .buttonStyle(ControlIconStyle())
                        .focused($focus, equals: .pip)
                }
            }
            .focusSection()
        }
        // Where the controls start, which the subtitles are kept above while they show.
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.frame(in: .global).minY
        } action: { top in
            controlsTop = top
            if shown { model.liftSubtitles(liftShare) }
        }
        .padding(.horizontal, Theme.px(20))
        .padding(.bottom, Theme.px(16))
        .padding(.top, Theme.px(64))
        .background(
            LinearGradient(colors: [.black.opacity(0.9), .black.opacity(0.5), .clear], startPoint: .bottom, endPoint: .top)
        )
    }

    private func failureCard(_ failure: String) -> some View {
        VStack(spacing: Theme.px(12)) {
            Text(L("This version didn't play")).font(Theme.font(Theme.xl, .semibold))
            Text(failure).font(Theme.font(Theme.sm)).foregroundStyle(Theme.gray300).multilineTextAlignment(.center)
            Text(L("Press Back to pick another version.")).font(Theme.font(Theme.xs)).foregroundStyle(Theme.gray400)
        }
        .padding(Theme.px(32))
        .frame(maxWidth: Theme.px(560))
        .background(RoundedRectangle(cornerRadius: Theme.px(16)).fill(Color(white: 17 / 255).opacity(0.95)))
    }

    /// The seek step the settings choose, in seconds.
    private var step: Double { Double(prefs.seekStep) }

    /// Goes to the place picked on the timeline and plays from there.
    private func goToPicked() {
        input()
        model.commitPending()
        if model.paused { model.togglePause() }
        wake()
    }

    // MARK: Skipping and the next episode

    /// Someone's there: the run of episodes played on by themselves starts over.
    private func input() { UnattendedPlays.count = 0 }

    /// The segment playing now, short of its last second.
    private var inside: MediaSegment? {
        let at = model.position
        return model.segments.first { at >= $0.start && at < $0.end - 1 }
    }

    /// Credits that end the episode, which the next episode's offer takes over from.
    private func endsEpisode(_ segment: MediaSegment) -> Bool {
        let duration = model.duration
        return duration > 0 && segment.end >= duration * 0.9 && duration - segment.end <= 30
    }

    /// Where the next episode is offered: at the credits when they end the episode, else the
    /// chosen lead before the end. None for a short video, or with the offer off.
    private var promptAt: Double? {
        guard model.nextEpisode != nil, model.party == nil, model.duration >= 40, prefs.nextPrompt != "off" else { return nil }
        if prefs.nextPrompt == "credits",
           let credits = model.segments.first(where: { $0.type == "Outro" && endsEpisode($0) }) {
            return credits.start
        }
        return model.duration - prefs.nextLead
    }

    private var upNextDue: Bool { model.started && (promptAt.map { model.position >= $0 } ?? false) }
    private var upNextShown: Bool { upNextDue && !upNextDismissed && !askingStill && !playingOn && finding == nil }
    private var counting: Bool { upNextShown && prefs.autoplayNext && !model.paused }

    private var skipShown: Bool {
        guard let offer, inside?.id == offer.id else { return false }
        // The next episode's offer stands in for skipping the credits.
        if offer.type == "Outro" && endsEpisode(offer) && upNextDue && !upNextDismissed { return false }
        return shown || offerFresh
    }

    /// A segment starting: skipped where the settings say, else offered for a few seconds.
    private func enter(_ segment: MediaSegment?) {
        freshTask?.cancel()
        offerFresh = false
        offer = nil
        guard let segment, !model.scrubbing, model.scrubTarget == nil else { return }
        switch prefs.segmentAction(segment.type) {
        case "skip":
            // Credits before the next episode's offer are left to it.
            if segment.type == "Outro" && endsEpisode(segment) && promptAt != nil { return }
            model.seek(to: segment.end)
            show(skippedLabel(segment.type))
        case "ask":
            offer = segment
            offerFresh = true
            freshTask = Task {
                try? await Task.sleep(for: .seconds(8))
                if !Task.isCancelled { offerFresh = false }
            }
        default:
            break
        }
    }

    private func skip(_ segment: MediaSegment) {
        input()
        offer = nil
        model.seek(to: segment.end)
        wake()
    }

    /// Shows `symbol` for a moment over the video.
    private func flash(_ symbol: String) {
        withAnimation(.easeOut(duration: 0.15)) { glance = symbol }
        glanceTask?.cancel()
        glanceTask = Task {
            try? await Task.sleep(for: .milliseconds(700))
            if !Task.isCancelled { withAnimation(.easeOut(duration: 0.25)) { glance = nil } }
        }
    }

    /// The back or forward symbol for a skip, with its seconds where the symbol has them.
    static func skipSymbol(back: Bool, seconds: Int) -> String {
        let name = back ? "gobackward" : "goforward"
        return [5, 10, 15, 30, 45, 60, 75, 90].contains(seconds) ? "\(name).\(seconds)" : name
    }

    private func show(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { notice = nil }
        }
    }

    private func skipLabel(_ type: String) -> String {
        ["Intro": L("Skip intro"), "Recap": L("Skip recap"), "Outro": L("Skip credits"), "Preview": L("Skip preview"),
         "Commercial": L("Skip ad")][type] ?? L("Skip")
    }

    private func skippedLabel(_ type: String) -> String {
        ["Intro": L("Skipped intro"), "Recap": L("Skipped recap"), "Outro": L("Skipped credits"), "Preview": L("Skipped preview"),
         "Commercial": L("Skipped ad")][type] ?? L("Skipped")
    }

    /// What another device's remote sends while the player is up; a new title closes it for the
    /// pages to play.
    private func remote(_ command: RemoteCommand) -> Bool {
        switch command {
        case .key(let key):
            switch key {
            case .pause: if !model.paused { model.togglePause() }
            case .play: if model.paused { model.togglePause() }
            case .toggle: model.togglePause()
            case .stop: close(); return true
            case .next: if model.nextEpisode != nil { playOn(auto: false) }
            case .previous: model.seek(to: 0)
            case .seek(let ms): model.seek(to: ms / 1000)
            case .skip(let ms): model.skip(ms / 1000)
            }
            wake()
            return true
        case .track(let audio, let index):
            model.selectServerTrack(audio: audio, index: index)
            return true
        case .play:
            close()
            return false
        case .show:
            return false
        }
    }

    /// Moves on to the next episode; by itself, after a run of them, it asks first.
    private func playOn(auto: Bool) {
        guard !playingOn else { return }
        guard let next = model.nextEpisode else { return close() }
        if auto {
            let limit = prefs.stillWatching
            if limit > 0 && UnattendedPlays.count + 1 >= limit {
                askingStill = true
                if !model.paused && !model.finished { model.togglePause() }
                return
            }
            UnattendedPlays.count += 1
        } else {
            input()
        }
        playingOn = true
        playNext(next)
    }

    private func upNextCard(_ next: Item) -> some View {
        HStack(spacing: Theme.px(14)) {
            if let client = session.client {
                RemoteImage(url: client.still(next, height: 180))
                    .frame(width: Theme.px(144), height: Theme.px(81))
                    .clipShape(RoundedRectangle(cornerRadius: Theme.px(8), style: .continuous))
            }
            VStack(alignment: .leading, spacing: Theme.px(6)) {
                Text(model.request.queue.isEmpty ? L("Next episode") : L("Up next")).font(Theme.font(Theme.xs, .medium)).foregroundStyle(Theme.gray400)
                Text(next.displayTitle).font(Theme.font(Theme.base, .semibold)).lineLimit(1)
                Button { playOn(auto: false) } label: {
                    Label(counting ? L("Playing in %@s", "\(max(1, Int(countdownLeft.rounded(.up))))") : L("Play next"),
                          systemImage: "play.fill")
                        .monospacedDigit()
                }
                .buttonStyle(SoftPillStyle(selected: true))
                .focused($focus, equals: .next)
            }
        }
        .padding(Theme.px(14))
        .frame(maxWidth: Theme.px(440), alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.px(14), style: .continuous).fill(Color(white: 17 / 255).opacity(0.95)))
        .overlay(RoundedRectangle(cornerRadius: Theme.px(14), style: .continuous).stroke(.white.opacity(0.1), lineWidth: Theme.px(1)))
        .transition(.opacity)
    }

    private var stillWatchingCard: some View {
        VStack(alignment: .leading, spacing: Theme.px(12)) {
            Text(L("Are you still watching?")).font(Theme.font(Theme.lg, .semibold))
            HStack(spacing: Theme.px(8)) {
                Button(L("Keep watching")) {
                    askingStill = false
                    playOn(auto: false)
                }
                .buttonStyle(SoftPillStyle(selected: true))
                .focused($focus, equals: .keepWatching)
                Button(L("Stop")) { close() }
                    .buttonStyle(SoftPillStyle())
                    .focused($focus, equals: .stop)
            }
        }
        .padding(Theme.px(18))
        .background(RoundedRectangle(cornerRadius: Theme.px(14), style: .continuous).fill(Color(white: 17 / 255).opacity(0.95)))
        .overlay(RoundedRectangle(cornerRadius: Theme.px(14), style: .continuous).stroke(.white.opacity(0.1), lineWidth: Theme.px(1)))
        .transition(.opacity)
    }

    // MARK: Showing and hiding

    /// Shows the controls, focusing `target` where given.
    private func reveal(_ target: PlayerFocus?) {
        shown = true
        if let target { focus = target }
        wake()
    }

    private func hide() {
        hideTask?.cancel()
        shown = false
        focus = .surface
        // The surface only takes focus once it is focusable, a pass after the controls go; set
        // then too, or the next click only finds it and a second one acts.
        DispatchQueue.main.async { if !shown, panel == nil { focus = .surface } }
    }

    /// Hides the controls a few seconds after the last press, while the video plays.
    private func wake() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, !model.paused, panel == nil, model.failure == nil, !DemoMode.holdsControls,
                  model.scrubTarget == nil else { return }
            hide()
        }
    }

    private func open(_ which: PlayerPanel) {
        hideTask?.cancel()
        panel = which
    }

    private func closePanel() {
        let from = panel
        panel = nil
        switch from {
        case .tracks: focus = .tracks
        case .audio: focus = .audio
        case .chapters: focus = .chapters
        case .speed: focus = .speed
        case .sync: focus = .sync
        case .episodes: focus = .episodes
        case nil: break
        }
        wake()
    }

    private func clock(_ seconds: Double) -> String {
        let total = Int(seconds.isFinite ? max(seconds, 0) : 0)
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// The timeline, as Apple's player and Plex's draw theirs: the purple bar, the time in a bubble that
/// follows the playhead with, while scrubbing, a frame from there; the
/// time played under its start and the time left under its end. While a place picked when paused
/// waits, a mark stays where the video is.
private struct TimelineBar: View {
    @ObservedObject var model: PlayerModel
    let focused: Bool
    let timeLeft: Bool
    let clock: (Double) -> String

    private static let barRoom = Theme.px(20)
    private static let previewWidth = Theme.px(280)

    var body: some View {
        let at = model.scrubTarget ?? model.position
        let active = focused || model.scrubTarget != nil
        VStack(spacing: Theme.px(8)) {
            GeometryReader { geometry in
                let width = geometry.size.width
                let x = { (seconds: Double) -> CGFloat in
                    model.duration > 0 ? CGFloat(min(max(seconds / model.duration, 0), 1)) * width : 0
                }
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.22))
                    Capsule().fill(.white.opacity(0.4)).frame(width: x(model.buffered))
                    Capsule().fill(Theme.ring).frame(width: x(at))
                    ForEach(model.chapters.dropFirst(), id: \.id) { chapter in
                        Rectangle()
                            .fill(Color.black.opacity(0.6))
                            .frame(width: Theme.px(2))
                            .offset(x: x(chapter.start) - Theme.px(1))
                    }
                }
                .frame(height: active ? Theme.px(10) : Theme.px(6))
                .clipShape(Capsule())
                .overlay(alignment: .leading) {
                    // Where the video is, while the place picked waits for Select.
                    if model.pending {
                        Capsule().fill(.white)
                            .frame(width: Theme.px(3), height: Theme.px(20))
                            .shadow(color: .black.opacity(0.5), radius: Theme.px(2))
                            .offset(x: x(model.position) - Theme.px(1.5))
                    }
                }
                .frame(maxHeight: .infinity)
                .overlay(alignment: .bottomLeading) {
                    // Above the bar, never over the controls beneath it.
                    if active {
                        bubble(at: at)
                            .frame(width: Self.previewWidth)
                            .offset(x: min(max(x(at) - Self.previewWidth / 2, 0), max(width - Self.previewWidth, 0)),
                                    y: -(Self.barRoom + Theme.px(6)))
                            .transition(.opacity)
                    }
                }
            }
            .frame(height: Self.barRoom)
            HStack {
                Text(clock(at))
                Spacer()
                // The time left, or the whole length, as the setting asks.
                Text(verbatim: timeLeft ? "-" + clock(max(model.duration - at, 0)) : clock(model.duration))
            }
            .font(Theme.font(Theme.sm, .medium))
            .foregroundStyle(Theme.gray300)
            .monospacedDigit()
        }
        .animation(.easeOut(duration: 0.15), value: active)
    }

    /// The time at the playhead, and a frame from there while scrubbing.
    private func bubble(at seconds: Double) -> some View {
        VStack(spacing: Theme.px(6)) {
            if model.scrubTarget != nil, let image = model.preview {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: Self.previewWidth, height: Self.previewWidth * 9 / 16)
                    .background(Color.black)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.px(10), style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: Theme.px(10), style: .continuous)
                        .stroke(.white.opacity(0.6), lineWidth: Theme.px(1.5)))
            }
            VStack(spacing: Theme.px(2)) {
                HStack(spacing: Theme.px(8)) {
                    Text(clock(seconds)).monospacedDigit()
                    if model.scrubSpeed != 0 {
                        HStack(spacing: Theme.px(4)) {
                            Image(systemName: model.scrubSpeed > 0 ? "forward.fill" : "backward.fill")
                            Text(verbatim: "\(abs(model.scrubSpeed))×").monospacedDigit()
                        }
                        .foregroundStyle(Theme.gray200)
                    }
                }
                .font(Theme.font(Theme.base, .semibold))
            }
            .padding(.horizontal, Theme.px(12))
            .padding(.vertical, Theme.px(5))
            .background(RoundedRectangle(cornerRadius: Theme.px(10), style: .continuous).fill(.black.opacity(0.7)))
        }
        .allowsHitTesting(false)
    }
}

/// The skip button over the video: white on dark, filling white with focus.
/// Draws nothing for being focused or pressed: the video is the whole surface.
private struct SurfaceStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

private struct SkipStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Focused { focused in
            configuration.label
                .font(Theme.font(Theme.base, .semibold))
                .foregroundStyle(focused ? .black : .white)
                .padding(.horizontal, Theme.px(18))
                .frame(height: Theme.px(44))
                .background(Capsule().fill(focused ? Color.white : Color.black.opacity(0.65)))
                .overlay(Capsule().stroke(.white.opacity(focused ? 0 : 0.4), lineWidth: Theme.px(1)))
                .scaleEffect(focused ? 1.05 : 1)
                .animation(.easeOut(duration: 0.12), value: focused)
                .opacity(configuration.isPressed ? 0.85 : 1)
        }
    }
}

/// The big white play button.
private struct BigPlayStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Inner(label: configuration.label)
    }

    private struct Inner<Label: View>: View {
        @Environment(\.isFocused) private var focused
        let label: Label

        var body: some View {
            label
                .font(.system(size: Theme.px(20), weight: .bold))
                .foregroundStyle(.black)
                .frame(width: Theme.px(52), height: Theme.px(52))
                .background(Circle().fill(.white))
                .focusRing(focused)
        }
    }
}

/// A bare icon in the control row, lit and ringed when focused.
private struct ControlIconStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Inner(label: configuration.label)
    }

    private struct Inner<Label: View>: View {
        @Environment(\.isFocused) private var focused
        let label: Label

        var body: some View {
            label
                .font(.system(size: Theme.px(22), weight: .regular))
                .foregroundStyle(focused ? Color.white : Color.white.opacity(0.85))
                .frame(width: Theme.px(44), height: Theme.px(44))
                .background(Circle().fill(focused ? Color.white.opacity(0.16) : .clear))
                .focusRing(focused)
        }
    }
}

/// A list beside the video: audio and subtitles, chapters, or speed.
private struct PlayerPanelView: View {
    @EnvironmentObject private var session: Session
    @ObservedObject var model: PlayerModel
    let panel: PlayerPanel
    /// Plays another episode, from the Episodes panel.
    let play: (Item) -> Void
    let done: () -> Void
    @State private var episodes: [Item] = []
    @EnvironmentObject private var prefs: Preferences
    /// Subtitles in other languages, which List only my languages keeps under More languages.
    @State private var allLanguages = false
    /// Where focus lands as the panel opens: the row that's on. Pressing the button that opens it
    /// leaves focus in the bar, from where a press right reaches the bar's next button instead.
    @FocusState private var landing: Bool

    /// The subtitles listed: with List only my languages, those in the user's languages, without a
    /// language, and the one on; the rest wait under More languages.
    private var listedSubtitles: [TrackInfo] {
        guard prefs.listOnlyMyLanguages == true, !allLanguages else { return model.subtitleTracks }
        let mine = model.tracks.subtitleLanguages
        return model.subtitleTracks.filter { track in
            track.id == model.activeSubtitle || LanguageCodes.normal(track.language) == nil
                || mine.contains { LanguageCodes.same($0, track.language) }
        }
    }

    private static let speeds: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.px(20)) {
                switch panel {
                case .tracks:
                    group(L("Subtitles")) {
                        row(L("Off"), on: model.activeSubtitle == nil) { model.selectSubtitle(nil) }
                        ForEach(listedSubtitles) { track in
                            row(label(track), on: track.id == model.activeSubtitle) { model.selectSubtitle(track.id) }
                        }
                        if listedSubtitles.count < model.subtitleTracks.count {
                            row(L("More languages"), on: false) { allLanguages = true }
                        }
                    }
                case .audio:
                    group(L("Audio")) {
                        if model.audioTracks.isEmpty {
                            Text(L("This version has one audio track."))
                                .font(Theme.font(Theme.sm))
                                .foregroundStyle(Theme.gray400)
                                .padding(.horizontal, Theme.px(12))
                                .focusable()
                        }
                        ForEach(model.audioTracks) { track in
                            row(label(track), detail: audioDetail(track), on: track.id == model.activeAudio) {
                                model.selectAudio(track.id)
                            }
                        }
                    }
                case .chapters:
                    group(L("Chapters")) {
                        // The chapter playing takes focus as the panel opens.
                        let playing = model.chapters.last { $0.start <= model.position }?.id ?? model.chapters.first?.id
                        ForEach(model.chapters, id: \.id) { chapter in
                            ChapterRow(model: model, chapter: chapter, time: clock(chapter.start)) {
                                model.seek(to: chapter.start)
                                done()
                            }
                            .modifier(LandsFocus(on: chapter.id == playing, landing: $landing))
                        }
                    }
                case .speed:
                    group(L("Speed")) {
                        ForEach(Self.speeds, id: \.self) { value in
                            row(value == 1 ? L("Normal") : String(format: "%g×", value), on: abs(model.speed - value) < 0.01) {
                                model.setSpeed(value)
                            }
                        }
                    }
                case .sync:
                    group(L("Subtitles")) {
                        stepper(model.subtitleDelay, step: 0.1, lands: true) { model.setSubtitleDelay($0) }
                    }
                    group(L("Audio")) {
                        stepper(model.audioDelay, step: 0.05) { model.setAudioDelay($0) }
                    }
                    Text(L("Later shows subtitles, or plays the sound, after the picture; earlier, before it. Kept for this title."))
                        .font(Theme.font(Theme.xs))
                        .foregroundStyle(Theme.gray400)
                        .padding(.horizontal, Theme.px(12))
                case .episodes:
                    group(model.request.item.parentIndexNumber.map { L("Season %@", "\($0)") } ?? L("Episodes")) {
                        if episodes.isEmpty { ProgressView().frame(maxWidth: .infinity) }
                        ForEach(episodes) { episode in
                            row(episode.displayTitle, detail: episode.userData?.played == true ? L("Watched") : episode.timeLeft,
                                on: episode.id == model.request.item.id) {
                                if episode.id != model.request.item.id { play(episode) }
                            }
                        }
                    }
                }
            }
            .padding(Theme.px(20))
        }
        .frame(width: Theme.px(400))
        .frame(maxHeight: .infinity)
        .background(Color(white: 11 / 255).opacity(0.95))
        .focusSection()
        .onExitCommand(perform: done)
        .task(id: panel) {
            // Once the rows are laid out, focus moves onto the one that's on.
            try? await Task.sleep(for: .milliseconds(60))
            landing = true
            if panel == .episodes {
                await loadEpisodes()
                try? await Task.sleep(for: .milliseconds(60))
                landing = true
            }
        }
    }

    /// The season playing, as its show lists it.
    private func loadEpisodes() async {
        let item = model.request.item
        guard let client = session.client, let userId = session.userId, let series = item.seriesId else { return }
        let found: ItemsResult? = try? await client.get("/Shows/\(series)/Episodes", ["userId": userId, "SeasonId": item.seasonId])
        // One not out yet can't play.
        episodes = (found?.items ?? []).filter { $0.locationType != "Virtual" }
    }

    /// Earlier, the value, later, and back to zero.
    private func stepper(_ value: Double, step: Double, lands: Bool = false, set: @escaping (Double) -> Void) -> some View {
        HStack(spacing: Theme.px(8)) {
            Button { set(value - step) } label: { Image(systemName: "minus") }
                .buttonStyle(ControlIconStyle())
                .modifier(LandsFocus(on: lands, landing: $landing))
            Text(value == 0 ? L("In sync") : String(format: "%+.2f s", value))
                .font(Theme.font(Theme.base, .semibold))
                .monospacedDigit()
                .frame(minWidth: Theme.px(110))
            Button { set(value + step) } label: { Image(systemName: "plus") }
                .buttonStyle(ControlIconStyle())
            Button(L("Reset")) { set(0) }
                .buttonStyle(SoftPillStyle())
                .disabled(value == 0)
        }
        .padding(.horizontal, Theme.px(8))
    }

    private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.px(4)) {
            Text(title)
                .font(Theme.font(Theme.sm, .semibold))
                .foregroundStyle(Theme.gray400)
                .padding(.horizontal, Theme.px(12))
                .padding(.bottom, Theme.px(4))
            content()
        }
    }

    private func row(_ text: String, detail: String? = nil, on: Bool, action: @escaping () -> Void) -> some View {
        rowButton(text, detail: detail, on: on, action: action)
            .modifier(LandsFocus(on: on, landing: $landing))
    }

    private func rowButton(_ text: String, detail: String? = nil, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Theme.px(10)) {
                Image(systemName: "checkmark")
                    .font(.system(size: Theme.px(13), weight: .semibold))
                    .opacity(on ? 1 : 0)
                Text(text).font(Theme.font(15)).lineLimit(1)
                Spacer(minLength: Theme.px(8))
                if let detail {
                    Text(detail).font(Theme.font(Theme.xs)).foregroundStyle(Theme.gray400).monospacedDigit()
                }
            }
            .padding(.horizontal, Theme.px(12))
            .frame(height: Theme.px(40))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(PanelRowStyle())
    }

    /// What tells audio tracks apart besides their language: the format, channels, Atmos or DTS:X,
    /// and commentary or audio description.
    private func audioDetail(_ track: TrackInfo) -> String? {
        let codecs = ["truehd": "TrueHD", "eac3": "DD+", "ac3": "DD", "dts": "DTS",
                      "aac": "AAC", "flac": "FLAC", "opus": "Opus", "mp3": "MP3", "pcm_s16le": "PCM", "pcm_s24le": "PCM"]
        var parts: [String] = []
        if let codec = codecs[track.codec.lowercased()] { parts.append(codec) }
        if track.isAtmos { parts.append("Atmos") } else if track.isDTSX { parts.append("DTS:X") }
        switch track.channels {
        case 1: parts.append(L("Mono"))
        case 2: parts.append(L("Stereo"))
        case 6: parts.append("5.1")
        case 8: parts.append("7.1")
        case let count where count > 2: parts.append(L("%@ ch", "\(count)"))
        default: break
        }
        if track.isCommentary { parts.append(L("Commentary")) }
        if track.isVisualImpaired { parts.append(L("Audio description")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func label(_ track: TrackInfo) -> String {
        var parts: [String] = []
        if !track.name.isEmpty { parts.append(track.name) }
        if let language = track.language, !language.isEmpty, !track.name.localizedCaseInsensitiveContains(language) {
            parts.append(AppLanguage.locale.localizedString(forLanguageCode: language) ?? language)
        }
        if track.isForced { parts.append(L("Forced")) }
        if track.isExternal { parts.append(L("Addon")) }
        return parts.isEmpty ? L("Track %@", "\(track.id)") : parts.joined(separator: " · ")
    }

    private func clock(_ seconds: Double) -> String {
        let total = Int(seconds)
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}

private struct PanelRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        Inner(label: configuration.label)
    }

    private struct Inner<Label: View>: View {
        @Environment(\.isFocused) private var focused
        let label: Label

        var body: some View {
            label
                .foregroundStyle(focused ? Color.black : Color.white)
                .background(
                    RoundedRectangle(cornerRadius: Theme.px(8), style: .continuous)
                        .fill(focused ? Color.white : Color.clear)
                )
        }
    }
}

/// A chapter with its picture: the server's, else a frame or trickplay thumbnail the model makes.
/// The panel row that's on takes focus as the panel opens.
private struct LandsFocus: ViewModifier {
    let on: Bool
    var landing: FocusState<Bool>.Binding

    func body(content: Content) -> some View {
        if on { content.focused(landing) } else { content }
    }
}

private struct ChapterRow: View {
    @ObservedObject var model: PlayerModel
    let chapter: PlayerChapter
    let time: String
    let action: () -> Void
    @State private var picture: CGImage?

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.px(12)) {
                ZStack {
                    Color(white: 0.12)
                    if let url = chapter.image {
                        AsyncImage(url: url) { phase in
                            if case .success(let image) = phase { image.resizable().aspectRatio(contentMode: .fill) }
                        }
                    } else if let picture {
                        Image(decorative: picture, scale: 1).resizable().aspectRatio(contentMode: .fill)
                    }
                }
                .frame(width: Theme.px(112), height: Theme.px(63))
                .clipShape(RoundedRectangle(cornerRadius: Theme.px(6), style: .continuous))
                VStack(alignment: .leading, spacing: Theme.px(2)) {
                    Text(chapter.name.isEmpty ? L("Chapter %@", "\(chapter.id + 1)") : chapter.name)
                        .font(Theme.font(15)).lineLimit(2)
                    Text(time).font(Theme.font(Theme.xs)).foregroundStyle(Theme.gray400).monospacedDigit()
                }
                Spacer(minLength: 0)
            }
            .padding(Theme.px(8))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(PanelRowStyle())
        .task(id: chapter.id) {
            // A little in, past a chapter's opening black.
            if chapter.image == nil { picture = await model.picture(at: chapter.start + 2) }
        }
    }
}
