import AetherEngineFeatures
import SafariServices
import UIKit
import WebKit

/// The video beneath, the subtitles over it, and the page on top drawing every screen and the player's controls.
@MainActor
final class RootViewController: UIViewController, WKNavigationDelegate, WKUIDelegate, UIGestureRecognizerDelegate {
    private let engine: AetherEngine
    private let videoView = AetherPlayerView()
    private let overlay = SubtitleOverlayView()
    /// The video and subtitles, full screen or as the page's mini player.
    private lazy var stage = VideoStage(video: videoView, subtitles: overlay)
    /// Where a drag of the small video started.
    private var dragFrom: CGPoint?
    private let thumbnails = ThumbnailStore()
    /// The stats the page's player asks for, over the video.
    private let stats = StatsLabel()
    private let levels = Levels()
    private let bridge = Bridge()
    /// The iPad's back swipe, from the window's edge rather than the screen's.
    private var windowEdgeSwipe: UIPanGestureRecognizer?
    private static let edgeBand: CGFloat = 24
    private var webView: WKWebView!
    /// The bottom bar as the system's Liquid glass, over the page's own unseen one.
    private var nativeBar: NativeBar!
    private var player: PlayerChannel!
    private var pictureInPicture: PictureInPicture!
    /// The web app's logo, covering the page until its own splash has drawn.
    private var launchLogo: LaunchLogo?

    private var fullscreen = false
    /**
     * Full screen holds an iPhone to landscape, as its own players do; the player's full screen button
     * lets it turn with the phone instead, and back (`rotation`). nil where full screen doesn't hold
     * it (an iPad, beside another app, or not full screen).
     */
    private var rotation: Rotation?
    private enum Rotation: String { case landscape, free }
    private var linksReady = false
    private var pendingLinks: [String] = []

    init() {
        do {
            engine = try AetherEngine()
        } catch {
            fatalError("AetherEngine could not start: \(error)")
        }
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let root = UIView()
        root.backgroundColor = .black

        engine.bind(view: videoView)
        overlay.isHidden = true
        stage.view.frame = root.bounds
        stage.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        root.addSubview(stage.view)
        // Over the video and under the page, which is clear where the video shows.
        root.addSubview(stats)
        levels.install(in: root)

        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(WebAssets(thumbnails: thumbnails), forURLScheme: WebAssets.scheme)
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.applicationNameForUserAgent = "AIOStreams-iOS/\(AppInfo.version)"
        configuration.websiteDataStore = .default()
        bridge.install(into: configuration.userContentController)
        configuration.userContentController.addUserScript(
            WKUserScript(source: LaunchLogo.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        )
        configuration.userContentController.addUserScript(
            WKUserScript(source: FullBleedWebView.columnStyle, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        )
        configuration.userContentController.addUserScript(
            WKUserScript(source: Haptics.script, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        )
        configuration.userContentController.addUserScript(
            WKUserScript(source: FullBleedWebView.noZoom, injectionTime: .atDocumentEnd, forMainFrameOnly: true)
        )
        if let seed = DemoMode.storageScript {
            configuration.userContentController.addUserScript(
                WKUserScript(source: seed, injectionTime: .atDocumentStart, forMainFrameOnly: true)
            )
        }

        let webView = FullBleedWebView(frame: .zero, configuration: configuration)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.bounces = false
        // WebKit's own back swipe slides the page off over a blank web view while the last page
        // loads again; the page's own back slide, fed by the edge swipes below, shows it at once.
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        webView.isInspectable = true
        webView.navigationDelegate = self
        webView.uiDelegate = self
        self.webView = webView
        bridge.webView = webView
        Haptics.shared.attach(to: webView)

        for view in [webView] as [UIView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                view.topAnchor.constraint(equalTo: root.topAnchor),
                view.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            ])
        }
        let bar = NativeBar(webView: webView)
        bar.frame = root.bounds
        bar.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        root.addSubview(bar)
        nativeBar = bar
        let cover = LaunchLogo(frame: root.bounds)
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        root.addSubview(cover)
        launchLogo = cover
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        player = PlayerChannel(engine: engine, overlay: overlay, thumbnails: thumbnails) { [weak self] message in
            self?.bridge.send(message)
        }
        stage.web = webView
        player.showVideo = { [weak self] shown in
            self?.stage.show(shown)
            self?.overlay.isHidden = !shown
        }
        // A swipe in from either edge goes back, as on Android: the page slides off with the finger
        // over the one beneath (upstream `back-slide.ts`, fed as the Android app feeds it).
        // On an iPad the window needn't reach the screen's edges (windowed apps, Stage Manager, Split
        // View, Slide Over), and a screen-edge swipe never starts there: it's a pan from the window's
        // edge instead (`gestureRecognizerShouldBegin`).
        if UIDevice.current.userInterfaceIdiom == .pad {
            let swipe = UIPanGestureRecognizer(target: self, action: #selector(backSwipe(_:)))
            swipe.maximumNumberOfTouches = 1
            swipe.delegate = self
            webView.addGestureRecognizer(swipe)
            webView.scrollView.panGestureRecognizer.require(toFail: swipe)
            windowEdgeSwipe = swipe
        } else {
            for edge in [UIRectEdge.left, .right] {
                let swipe = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(backSwipe(_:)))
                swipe.edges = edge
                webView.addGestureRecognizer(swipe)
                webView.scrollView.panGestureRecognizer.require(toFail: swipe)
            }
        }
        // Drags of the small video, which the page can't follow over the app's own video.
        let drag = UIPanGestureRecognizer(target: self, action: #selector(dragMiniPlayer(_:)))
        drag.delegate = self
        view.addGestureRecognizer(drag)
        pictureInPicture = PictureInPicture(engine: engine, channel: player) { [weak self] message in
            self?.bridge.send(message)
        }
        player.mediaChanged = { [weak self] in self?.pictureInPicture?.refresh() }
        player.leavingChanged = { [weak self] on in
            guard let pip = self?.pictureInPicture, pip.automaticEnabled != on else { return }
            pip.automaticEnabled = on
        }
        player.inPictureInPicture = { [weak self] in self?.pictureInPicture?.takesVideo == true }
        player.statsOverlay = { [weak self] shown in
            guard let self else { return }
            self.stats.show(shown ? self.engine : nil)
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            await self?.offerUpdate()
        }
        // The window draws the subtitles itself while it's open.
        pictureInPicture.changed = { [weak self] active in
            guard let self else { return }
            self.overlay.isHidden = active || !self.player.hasMedia
        }
        pictureInPicture.restore = { [weak self] in self?.view.window?.makeKeyAndVisible() }
        pictureInPicture.failed = { [weak self] in
            guard let self, self.presentedViewController == nil,
                  UIApplication.shared.applicationState == .active else { return }
            let alert = UIAlertController(title: String(localized: "Picture in Picture"),
                                          message: String(localized: "Picture in Picture isn't available for this video right now."),
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default))
            self.present(alert, animated: true)
        }
        DownloadQueue.shared.send = { [weak self] message in self?.bridge.send(message) }
        bridge.onMessage = { [weak self] type, message in self?.handle(type, message) }
        EngineHost.shared.send = { [weak self] json in self?.bridge.send(json: json) }
        webView.load(URLRequest(url: DemoMode.startURL ?? WebAssets.startURL))
        stuckTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkStuck() }
        }
    }

    // MARK: - A page stuck loading

    /// Since when the page has shown nothing but its loading spinner, or not answered at all.
    private var stuckSince: Date?
    /// The reset was offered for this page load.
    private var stuckOffered = false
    private var probing = false
    private var stuckTimer: Timer?
    private static let stuckAfter: TimeInterval = 20

    /// True while the whole page is one loading spinner, or blank.
    private static let stuckProbe = """
    (() => {
      const big = (e) => {
        const r = e.getBoundingClientRect();
        return r.width >= innerWidth * 0.9 && r.height >= innerHeight * 0.9;
      };
      if ([...document.querySelectorAll('.UI-LoadingOverlay__overlay')].some(big)) return true;
      return !document.body || (!document.body.innerText.trim() && !document.querySelector('video'));
    })()
    """

    /// Saved web data that went bad left the page on its spinner after every launch, and only
    /// reinstalling helped (issue #10): after a while, offer to clear it instead.
    private func checkStuck() {
        // Never over something playing, whose page can show nothing on purpose.
        guard !stuckOffered, presentedViewController == nil, player?.hasMedia != true, !fullscreen,
              UIApplication.shared.applicationState == .active else {
            stuckSince = nil
            return
        }
        // An answer still outstanding from the last look counts as stuck too.
        if probing {
            noteStuck(true)
            return
        }
        probing = true
        webView.evaluateJavaScript(Self.stuckProbe) { [weak self] result, _ in
            guard let self else { return }
            probing = false
            noteStuck((result as? Bool) == true)
        }
    }

    private func noteStuck(_ stuck: Bool) {
        guard stuck else {
            stuckSince = nil
            return
        }
        let since = stuckSince ?? Date()
        stuckSince = since
        if Date().timeIntervalSince(since) >= Self.stuckAfter { offerReset() }
    }

    private func offerReset() {
        guard !stuckOffered, presentedViewController == nil else { return }
        stuckOffered = true
        AppLog.warn("app", "the page has been loading for \(Int(Self.stuckAfter))s; offering a reset")
        let alert = UIAlertController(
            title: String(localized: "AIOStreams is taking a long time to start"),
            message: String(localized: "If it stays stuck, resetting clears the app's saved data and sign-ins, as reinstalling would. Your downloads stay."),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: String(localized: "Keep waiting"), style: .cancel) { [weak self] _ in
            // Asks again if it is still stuck a while later.
            self?.stuckSince = nil
            self?.stuckOffered = false
        })
        alert.addAction(UIAlertAction(title: String(localized: "Reset"), style: .destructive) { [weak self] _ in
            self?.resetWebData()
        })
        present(alert, animated: true)
    }

    private func resetWebData() {
        AppLog.warn("app", "clearing the page's saved data")
        let store = webView.configuration.websiteDataStore
        store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) { [weak self] in
            guard let self else { return }
            player?.pageLoading()
            webView.load(URLRequest(url: WebAssets.startURL))
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // A turn or resize moves the page's frame with it.
        stage.refresh()
    }

    // MARK: - Back swipe

    /// The finger's share of the width, which the page moves by; let go past a third, or flicked,
    /// it goes back, else it slides home again. Full screen, the player keeps the edges.
    @objc private func backSwipe(_ swipe: UIPanGestureRecognizer) {
        let width = max(webView.bounds.width, 1)
        let fromRight = (swipe as? UIScreenEdgePanGestureRecognizer).map { $0.edges == .right }
            ?? (swipeStart(swipe) > width / 2)
        let sign: CGFloat = fromRight ? -1 : 1
        let progress = min(max(sign * swipe.translation(in: webView).x / width, 0), 1)
        switch swipe.state {
        case .began:
            guard !fullscreen else {
                swipe.isEnabled = false
                swipe.isEnabled = true
                return
            }
            bridge.send(["type": "back-gesture", "event": "start", "fromRight": fromRight])
        case .changed:
            bridge.send(["type": "back-gesture", "event": "move", "progress": progress])
        case .ended:
            let flicked = sign * swipe.velocity(in: webView).x > 600
            if progress > 0.33 || (flicked && progress > 0.05) {
                bridge.send(["type": "back"])
            } else {
                bridge.send(["type": "back-gesture", "event": "cancel"])
            }
        case .cancelled, .failed:
            bridge.send(["type": "back-gesture", "event": "cancel"])
        default:
            break
        }
    }

    // MARK: - The mini player's drag

    /// Only a drag that starts on the small video, where the page lets it be dragged.
    /// Where a swipe's finger came down, across the page.
    private func swipeStart(_ swipe: UIPanGestureRecognizer) -> CGFloat {
        swipe.location(in: webView).x - swipe.translation(in: webView).x
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if let swipe = windowEdgeSwipe, gestureRecognizer === swipe {
            // A sideways pan inward from within a finger's width of the window's left or right edge.
            let start = swipeStart(swipe), width = webView.bounds.width, velocity = swipe.velocity(in: webView)
            guard !fullscreen, abs(velocity.x) > abs(velocity.y) else { return false }
            return (start <= Self.edgeBand && velocity.x > 0) || (start >= width - Self.edgeBand && velocity.x < 0)
        }
        guard gestureRecognizer is UIPanGestureRecognizer, gestureRecognizer.view === view else { return true }
        guard let rect = stage.draggableRect else { return false }
        return rect.contains(gestureRecognizer.location(in: webView))
    }

    /// The page reads where the video was let go and docks it in the nearest corner.
    @objc private func dragMiniPlayer(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began:
            dragFrom = stage.draggableRect?.origin
            bridge.send(["type": "player-frame", "event": "grabbed"])
        case .changed, .ended, .cancelled:
            guard let start = dragFrom else { return }
            let moved = pan.translation(in: webView)
            let origin = CGPoint(x: start.x + moved.x, y: start.y + moved.y)
            stage.drag(to: origin)
            let done = pan.state != .changed
            bridge.send(["type": "player-frame", "event": done ? "moved" : "moving", "x": origin.x, "y": origin.y])
            if done { dragFrom = nil }
        default:
            break
        }
    }

    override var prefersStatusBarHidden: Bool { fullscreen }
    override var prefersHomeIndicatorAutoHidden: Bool { fullscreen }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { fullscreen ? .all : [] }

    // MARK: - Messages

    private func handle(_ type: String, _ message: [String: Any]) {
        if player.handle(type, message) { return }
        if DownloadQueue.shared.handle(type, message) { return }
        switch type {
        case "haptic":
            if let kind = message["kind"] as? String { Haptics.shared.play(kind) }
        case "haptics":
            if let on = JSON.flag(message["on"]) { Haptics.shared.enabled = on }
        case "app-info":
            bridge.send([
                "type": "app-info",
                "app": AppInfo.version,
                "platform": "ios",
                "mpv": NSNull(),
                "ffmpeg": NSNull(),
                "player": AppInfo.player,
                "engine": EngineHost.version.map { $0 as Any } ?? NSNull(),
            ])
        case "player-frame":
            // The mini player: where the page wants the video, or nil for full screen.
            stage.place(VideoFrame.from(message))
        case "splash-shown":
            // The page shows the same logo now.
            launchLogo?.lift()
            launchLogo = nil
        case "pip":
            // The page's Picture in Picture button; `value: false` asks to leave it.
            if JSON.flag(message["value"]) == false { pictureInPicture.stopForRestore() }
            else { pictureInPicture.toggle() }
        case "nav-bar":
            nativeBar.update(message)
        case "fullscreen":
            setFullscreen(JSON.flag(message["value"]) ?? !fullscreen)
        case "rotation":
            // The player's full screen button on an iPhone: `free` says which, or it changes.
            turnFreely(JSON.flag(message["free"]) ?? (rotation != .free))
        case "update-check":
            // Updates come from wherever the IPA was installed from.
            bridge.send(["type": "update-state", "state": "off", "channel": NSNull(), "version": NSNull(), "error": NSNull()])
        case "external-players":
            bridge.send(["type": "external-players", "players": [Any]()])
        case "video-output":
            bridge.send(["type": "video-output", "outputs": [Any](), "running": "system", "chosen": "system"])
        case "audio-devices":
            bridge.send(["type": "audio-devices", "devices": NSNull()])
        case "youtube-resolve":
            // A trailer: the page plays the stream the app finds, as the Android and desktop apps do.
            let request = message["request"] ?? ""
            YouTube.resolve(message["id"] as? String ?? "") { [weak self] stream in
                var answer: [String: Any] = ["type": "youtube-resolved", "request": request, "url": stream?.url ?? NSNull()]
                if let language = stream?.originalLanguage { answer["originalLanguage"] = language }
                self?.bridge.send(answer)
            }
        case "licenses":
            bridge.send(AppInfo.licenses)
        case "diagnostics":
            bridge.send(["type": "diagnostics", "text": diagnostics(web: message["web"] as? String, server: message["server"] as? String)])
        case "share-diagnostics":
            // Settings > iOS app > Open: the log and device details, to send wherever the person likes.
            let share = UIActivityViewController(activityItems: [diagnostics(web: nil, server: nil)], applicationActivities: nil)
            share.popoverPresentationController?.sourceView = view
            share.popoverPresentationController?.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
            present(share, animated: true)
        case "crash-report":
            bridge.send(["type": "crash-report"])
        case "subtitle-font":
            // Settings > Subtitles > Font file: kept and registered for the player's subtitles, or dropped.
            do {
                try SubtitleFont.shared.keep(name: message["name"] as? String, base64: message["data"] as? String)
                bridge.send(["type": "subtitle-font"])
            } catch {
                AppLog.warn("subtitle-font", error.localizedDescription)
                bridge.send(["type": "error", "message": "subtitle font: \(error.localizedDescription)"])
            }
        case "links-ready":
            linksReady = true
            for link in pendingLinks { bridge.send(["type": "link", "url": link]) }
            pendingLinks.removeAll()
        case "save-file":
            saveFile(name: message["name"] as? String ?? "file.txt", text: message["text"] as? String ?? "")
        case "restart":
            webView.reload()
        case "log":
            let level = message["level"] as? String
            let text = message["message"] as? String ?? ""
            level == "warn" ? AppLog.warn("web", text) : AppLog.info("web", text)
        case "web-error":
            AppLog.warn("web", message["message"] as? String ?? "")
        case "levels":
            bridge.send(levels.reading)
        case "set-level":
            levels.set(message["level"] as? String, JSON.number(message["value"]))
        case "exit", "open-logs", "player-key", "window-buttons", "discord-check", "external-choose",
             "external-open", "external-close", "watch-next", "keyboard-completions", "player-engine",
             "player-retry", "crash-seen", "voice-search", "voice-cancel":
            break
        default:
            AppLog.info("bridge", "unhandled \(type)")
        }
    }

    func openLink(_ url: URL) {
        guard url.scheme == WebAssets.scheme else { return }
        if linksReady, bridge.connected {
            bridge.send(["type": "link", "url": url.absoluteString])
        } else {
            pendingLinks.append(url.absoluteString)
        }
    }

    /// The app has the whole screen, rather than a part of it in Split View or Slide Over.
    private var ownsScreen: Bool {
        guard let window = view.window, let screen = window.windowScene?.screen else { return true }
        let size = window.bounds.size, full = screen.bounds.size
        return abs(size.width - full.width) < 1 && abs(size.height - full.height) < 1
            || abs(size.width - full.height) < 1 && abs(size.height - full.width) < 1
    }

    private func setFullscreen(_ on: Bool) {
        fullscreen = on
        nativeBar.suspended = on
        // Landscape for the player only with the whole screen; beside another app, the window stays as it is.
        let turns = on && ownsScreen
        // Only an iPhone keeps to it: iPadOS turns an app that runs beside others whichever way it's held.
        rotation = turns && traitCollection.userInterfaceIdiom == .phone ? .landscape : nil
        AppDelegate.orientations = turns ? .landscape : .allButUpsideDown
        setNeedsUpdateOfSupportedInterfaceOrientations()
        if let scene = view.window?.windowScene, turns || !on {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: turns ? .landscape : .allButUpsideDown)) { error in
                AppLog.info("app", "orientation: \(error.localizedDescription)")
            }
        }
        setNeedsStatusBarAppearanceUpdate()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        sendFullscreen()
    }

    /** Lets the full screen player turn with the phone, or holds it to landscape again; still full screen either way. */
    private func turnFreely(_ free: Bool) {
        guard fullscreen, rotation != nil else { return }
        rotation = free ? .free : .landscape
        let allowed: UIInterfaceOrientationMask = free ? .allButUpsideDown : .landscape
        AppDelegate.orientations = allowed
        // Let go, the screen turns to however the phone is held; held again, it turns back to landscape.
        setNeedsUpdateOfSupportedInterfaceOrientations()
        if !free, let scene = view.window?.windowScene {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscape)) { error in
                AppLog.info("app", "orientation: \(error.localizedDescription)")
            }
        }
        sendFullscreen()
    }

    /** Full screen for the page, and whether it holds the screen to landscape. */
    private func sendFullscreen() {
        var message: [String: Any] = ["type": "fullscreen", "value": fullscreen]
        if let rotation { message["rotation"] = rotation.rawValue }
        bridge.send(message)
    }

    /// The app, the device and its screen, the player's state and the recent log, for a problem report.
    private func diagnostics(web: String?, server: String?) -> String {
        [
            "App: AIOStreams iOS \(AppInfo.version)",
            "Device: \(AppInfo.deviceModel), iOS \(UIDevice.current.systemVersion)",
            "Screen: \(view.bounds.size), margins \(view.safeAreaInsets)",
            "Web: \(web ?? "?")",
            "Server: \(server ?? "none")",
            "Stream engine: \(EngineHost.version ?? "not in this build")",
            player.diagnostics,
            "",
            AppLog.recent,
        ].joined(separator: "\n")
    }

    private func saveFile(name: String, text: String) {
        let safe = name.replacingOccurrences(of: "/", with: "_")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(safe)
        guard (try? text.write(to: file, atomically: true, encoding: .utf8)) != nil else { return }
        let share = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        share.popoverPresentationController?.sourceView = view
        share.popoverPresentationController?.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        present(share, animated: true)
    }

    /// A newer release, once for each version: where to get it, or later.
    private func offerUpdate() async {
        guard DemoMode.storageScript == nil, let version = await UpdateCheck.newer(),
              UserDefaults.standard.string(forKey: "update.offered") != version,
              presentedViewController == nil else { return }
        UserDefaults.standard.set(version, forKey: "update.offered")
        let alert = UIAlertController(title: String(localized: "Update available"),
                                      message: String(localized: "AIOStreams \(version) is out. Install it the way you installed this copy."),
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Later"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "See the release"), style: .default) { [weak self] _ in
            self?.openExternally(UpdateCheck.page)
        })
        present(alert, animated: true)
    }

    private func openExternally(_ url: URL) {
        if url.scheme == "http" || url.scheme == "https" {
            present(SFSafariViewController(url: url), animated: true)
        } else {
            UIApplication.shared.open(url)
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else { return decisionHandler(.cancel) }
        let ours = url.scheme == WebAssets.scheme && url.host == "localhost"
        // Frames the page embeds (trailers, sign-in pages) load in place; anything else leaves the app.
        if ours || url.scheme == "about" || navigationAction.targetFrame?.isMainFrame == false {
            return decisionHandler(.allow)
        }
        openExternally(url)
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // A loaded page learns where the status column is again.
        (webView as? FullBleedWebView)?.applyColumn()
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        nativeBar.reset()
        bridge.pageLoading()
        linksReady = false
        stuckSince = nil
        stuckOffered = false
        player?.pageLoading()
        if fullscreen { setFullscreen(false) }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        nativeBar.reset()
        AppLog.warn("app", "the page's process ended; loading it again")
        // On the player's page, the page opens the title again as it loads.
        let path = webView.url?.path ?? ""
        player?.pageLoading(reopens: path.hasPrefix("/play/") && !path.hasPrefix("/play/trailer/"))
        webView.reload()
    }

    // MARK: - WKUIDelegate

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url { openExternally(url) }
        return nil
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable () -> Void
    ) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default) { _ in completionHandler() })
        present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { _ in completionHandler(false) })
        alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default) { _ in completionHandler(true) })
        present(alert, animated: true)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor @Sendable (String?) -> Void
    ) {
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { $0.text = defaultText }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { _ in completionHandler(nil) })
        alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default) { [weak alert] _ in
            completionHandler(alert?.textFields?.first?.text)
        })
        present(alert, animated: true)
    }
}
