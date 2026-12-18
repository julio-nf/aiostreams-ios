import AetherEngineFeatures
@preconcurrency import AVKit
import Combine
import CoreMedia
import UIKit

/// AVKit owns the floating window. Controllers are prepared while a title plays, so iOS can start
/// PiP during a real app switch, with Settings' Start PiP Automatically, as well as from the page's
/// Picture in Picture button. Ported from the 9pbpsvr6f9-alt/aiostreams-ios fork.
@MainActor
final class PictureInPicture: NSObject {
    private let engine: AetherEngine
    private let channel: PlayerChannel
    private let send: ([String: Any]) -> Void
    private var controller: AVPictureInPictureController?
    private var sourceKey: ObjectIdentifier?
    private var softwareSource: SoftwarePiPSource?
    private var retired: [ObjectIdentifier: (AVPictureInPictureController, SoftwarePiPSource?)] = [:]
    private var bag = Set<AnyCancellable>()
    private var starting = false
    private var restoring = false
    private var wasActive = false
    private var backgrounded = false
    private var manualRequest = false
    /// An automatic start refused (off under Leaving the app), whose started and stopped callbacks are
    /// AVKit's alone: no window for the page, no pause as from the window's own close button.
    private var refusing = false
    /// A controller kept for the player's button while Picture in Picture is off under Leaving the app:
    /// from the press until its window closes.
    private var forButton = false
    /// The button's wait for a controller just made to become possible, which a newer press or a stop drops.
    private var buttonWait: Task<Void, Never>?
    /// iOS has said the button's window is about to open (`willStart`), for `nudgeIfHeld`.
    private var startHeard = false
    /// Settings > Player > Leaving the app > Picture in Picture: whether the window opens by itself as
    /// the app leaves. The player's button opens it either way.
    /// Kept for the next launch, so it holds before the page has sent it with the first video.
    var automaticEnabled = UserDefaults.standard.object(forKey: PictureInPicture.automaticKey) as? Bool ?? true {
        didSet {
            guard automaticEnabled != oldValue else { return }
            UserDefaults.standard.set(automaticEnabled, forKey: Self.automaticKey)
            AppLog.info("pip", "opening by itself on leaving: \(automaticEnabled ? "on" : "off")")
            refresh()
        }
    }
    private static let automaticKey = "pip.automatic"
    var changed: (Bool) -> Void = { _ in }
    var restore: () -> Void = {}
    var failed: () -> Void = {}

    init(engine: AetherEngine, channel: PlayerChannel, send: @escaping ([String: Any]) -> Void) {
        self.engine = engine
        self.channel = channel
        self.send = send
        super.init()
        engine.$currentAVPlayer.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refresh() }.store(in: &bag)
        engine.$softwarePiPSource.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refresh() }.store(in: &bag)
        engine.$state.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refresh() }.store(in: &bag)
        engine.$hasFirstFrameReadyForDisplay.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refresh() }.store(in: &bag)
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                guard let self else { return }
                self.backgrounded = true
            }.store(in: &bag)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                guard let self else { return }
                let returned = self.backgrounded
                self.backgrounded = false
                let fromWindow = self.active || self.starting
                if returned && fromWindow { self.stopForRestore() }
                if returned {
                    // A background WebKit process can miss didStop's message. Always resync inline UI.
                    self.changed(false)
                    self.send(["type": "pip", "value": false])
                }
                self.refresh()
            }.store(in: &bag)
    }

    var active: Bool { controller?.isPictureInPictureActive == true }
    /// The window has the video, or is taking it.
    var takesVideo: Bool { active || starting }
    private var policy: PictureInPicturePolicy {
        PictureInPicturePolicy(supported: AVPictureInPictureController.isPictureInPictureSupported(),
                               hasMedia: channel.hasMedia,
                               playing: engine.state == .playing,
                               sourceAvailable: engine.nativePlayerLayer != nil || engine.softwarePiPSource != nil,
                               automaticEnabled: automaticEnabled)
    }

    func refresh() {
        guard policy.prepares else {
            if active || starting {
                let p = policy
                AppLog.warn("pip", "no longer eligible (media \(p.hasMedia), source \(p.sourceAvailable)); closing it")
            }
            // The video went, and with it whatever the button asked for.
            forButton = false
            buttonWait?.cancel()
            buttonWait = nil
            clear(); return
        }
        // Off under Leaving the app, no controller is kept: iOS 27.3 started one by itself on every
        // swipe home with canStartPictureInPictureAutomaticallyFromInline false, and a stop asked of it
        // took only once the app came back, so the window stayed up meanwhile. With no controller there's
        // nothing to start. The player's button makes one as it's pressed (`toggle`).
        guard automaticEnabled || forButton || active || starting else {
            if controller != nil {
                AppLog.info("pip", "no controller kept: off under Leaving the app")
                clear()
            }
            return
        }
        let native = engine.nativePlayerLayer
        let software = native == nil ? engine.softwarePiPSource : nil
        let key = native.map { ObjectIdentifier($0) } ?? software.map { ObjectIdentifier($0.layer) }
        if key != sourceKey {
            if active || starting {
                AppLog.warn("pip", "the video's picture changed under the window (\(native != nil ? "native" : software != nil ? "software" : "none")); closing it")
            }
            clear()
            sourceKey = key
            softwareSource = software // AVKit's sample-buffer content source holds its delegate weakly.
            controller = native.flatMap { AVPictureInPictureController(playerLayer: $0) }
                ?? software?.makePictureInPictureController()
            controller?.delegate = self
        }
        // AVKit owns automatic entry and honors iOS's Start PiP Automatically preference.
        // Do not emulate a manual button press from didEnterBackground to override that setting.
        controller?.canStartPictureInPictureAutomaticallyFromInline = policy.automatic
    }

    func toggle() {
        guard !starting else { return }
        if active { stopForRestore(); return }
        buttonWait?.cancel()
        let made = controller == nil
        forButton = !automaticEnabled
        refresh()
        guard policy.prepares, let controller else { return buttonFailed() }
        AppLog.info("pip", "button pressed (\(made ? "controller made now" : "controller ready"), "
            + "possible \(controller.isPictureInPicturePossible))")
        if controller.isPictureInPicturePossible { return start(controller) }
        // A controller just made for the button (off under Leaving the app): AVKit finds the window
        // possible a moment later. Waited for, up to `possibleWait`.
        AppLog.info("pip", "waiting for the window to be possible")
        buttonWait = Task { [weak self] in
            let until = ProcessInfo.processInfo.systemUptime + Self.possibleWait
            while ProcessInfo.processInfo.systemUptime < until {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard let self, !Task.isCancelled, controller === self.controller else { return }
                if controller.isPictureInPicturePossible { return self.start(controller) }
            }
            guard let self, !Task.isCancelled else { return }
            AppLog.warn("pip", "the window never became possible")
            self.buttonFailed()
        }
    }

    /// The longest the button waits for a controller just made to become possible.
    private static let possibleWait: TimeInterval = 3

    private func start(_ controller: AVPictureInPictureController) {
        buttonWait = nil
        manualRequest = true
        refusing = false
        starting = true
        startHeard = false
        controller.startPictureInPicture()
        nudgeIfHeld(controller)
    }

    /**
     * iOS can hold a start asked of a controller made for the press until the app leaves the screen,
     * and open the window only then (Picture in Picture off under Leaving the app, iOS 27.3: nothing
     * showed until a swipe home). With nothing heard from iOS after `heldFor`, the app goes to the
     * Home screen itself, as that swipe would.
     */
    private func nudgeIfHeld(_ controller: AVPictureInPictureController) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.heldFor) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, controller === self.controller, self.starting, !self.startHeard,
                      UIApplication.shared.applicationState == .active else { return }
                AppLog.info("pip", "iOS held the window with the app in front; to the Home screen")
                suspendApp()
            }
        }
    }

    /// How long the button waits to hear iOS open the window before leaving the app itself.
    private static let heldFor: TimeInterval = 1

    /// The button's window didn't open: told to the page, and a controller made for it alone dropped.
    private func buttonFailed() {
        buttonWait = nil
        forButton = false
        refresh()
        failed()
    }

    /// The button's window has closed, or never opened: a controller made for it alone goes, once AVKit
    /// is done with this callback.
    private func buttonDone() {
        guard forButton else { return }
        forButton = false
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func stopForRestore() {
        restoring = true
        controller?.stopPictureInPicture()
    }

    func clear() {
        if let controller {
            controller.canStartPictureInPictureAutomaticallyFromInline = false
            if controller.isPictureInPictureActive || starting {
                retired[ObjectIdentifier(controller)] = (controller, softwareSource)
                controller.stopPictureInPicture()
            } else { controller.delegate = nil }
        }
        controller = nil
        sourceKey = nil
        softwareSource = nil
        starting = false
        restoring = false
        wasActive = false
        manualRequest = false
        refusing = false
        setActive(false)
    }

    private func setActive(_ on: Bool) {
        engine.pictureInPictureActive = on
        if !on {
            engine.setNativeSubtitleRendering(false)
            engine.currentAVPlayer?.currentItem?.textStyleRules = nil
        }
        changed(on)
        send(["type": "pip", "value": on])
    }
}

extension PictureInPicture: @preconcurrency AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        guard controller === self.controller else { controller.stopPictureInPicture(); return }
        // Off under Leaving the app, the window doesn't open by itself, whatever AVKit decided: a user
        // with it off saw it open on every swipe home (iOS 27.3), the flag below false or not.
        if !manualRequest && !automaticEnabled {
            AppLog.warn("pip", "an automatic start with it off under Leaving the app (flag \(controller.canStartPictureInPictureAutomaticallyFromInline)); stopped")
            refusing = true
            controller.stopPictureInPicture()
            return
        }
        startHeard = true
        AppLog.info("pip", "starting (\(manualRequest ? "button" : "automatic"))")
        starting = true
        restoring = false
        engine.pictureInPictureActive = true // Arm the engine before its background lifecycle decision.
        engine.currentAVPlayer?.currentItem?.textStyleRules = Self.captionRules(channel.subtitleLook)
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        guard controller === self.controller else { controller.stopPictureInPicture(); return }
        guard !refusing else { controller.stopPictureInPicture(); return }
        AppLog.info("pip", "started")
        let fromButton = manualRequest
        starting = false
        manualRequest = false
        wasActive = true
        setActive(true)
        engine.setNativeSubtitleRendering(true)
        // From the page's button, on to the Home screen with the window, as the Apple TV app does.
        if fromButton { leaveApp() }
    }

    /**
     * To the Home screen once the window shows, as pressing Home would (`suspendApp`), so the window
     * floats over it rather than over the page's empty player. Tried again while the app is still in
     * front or settling, five times at most, 0.8 s apart. Coming back to the app, or
     * the window's button, brings the video back (`didBecomeActive`, `restoreUserInterface…`).
     */
    private func leaveApp(attempt: Int = 1) {
        // The app's own record of the window, not the controller's: one made for the button a moment
        // before could still say inactive here, and the app stayed in front (Picture in Picture off
        // under Leaving the app, iOS 27.3).
        guard wasActive else {
            AppLog.info("pip", "not to the Home screen: the window closed")
            return
        }
        let state = UIApplication.shared.applicationState
        guard state != .background else { return }
        if state == .active {
            AppLog.info("pip", "to the Home screen (try \(attempt))")
            suspendApp()
        } else {
            // Inactive while the window settles: waited out rather than given up on.
            AppLog.info("pip", "to the Home screen: the app is still settling (try \(attempt)), waiting")
        }
        guard attempt < 5 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            MainActor.assumeIsolated { self?.leaveApp(attempt: attempt + 1) }
        }
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        guard controller === self.controller else { retired.removeValue(forKey: ObjectIdentifier(controller)); return }
        if refusing { refusing = false; return }
        AppLog.warn("pip", "could not start: \(error.localizedDescription)")
        let report = manualRequest
        starting = false
        manualRequest = false
        wasActive = false
        setActive(false)
        buttonDone()
        if report { failed() }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        guard controller === self.controller else { retired.removeValue(forKey: ObjectIdentifier(controller)); return }
        if refusing {
            refusing = false
            AppLog.info("pip", "the refused start closed")
            return
        }
        let pause = PictureInPicturePolicy.pausesWhenStopped(wasActive: wasActive, restoring: restoring)
        AppLog.info("pip", restoring ? "closed to return to the app" : "closed")
        starting = false
        wasActive = false
        restoring = false
        setActive(false)
        buttonDone()
        if pause { channel.pauseFromPictureInPicture() }
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        guard controller === self.controller else { completionHandler(false); return }
        AppLog.info("pip", "returning to the app")
        restoring = true
        restore()
        changed(false)
        send(["type": "pip", "value": false])
        completionHandler(true)
    }
}

extension PictureInPicture {
    /// The AVPlayer path's window draws the stream's WebVTT captions in the system's boxed style.
    /// These rules ask for the app's look instead: its text colour and font, no box unless the look
    /// has one, and an outline (or a shadow) edge. Settings > Accessibility > Subtitles & Captioning
    /// can still win over them. The software path draws the system caption style into the frames
    /// and has no hook for the app's look in AetherEngine 7.64.0 or 7.65.0.
    static func captionRules(_ look: SubtitleLook) -> [AVTextStyleRule] {
        func argb(_ color: UIColor) -> [NSNumber] {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            guard color.getRed(&r, green: &g, blue: &b, alpha: &a) else { return [1, 1, 1, 1] }
            return [a, r, g, b].map { NSNumber(value: Double($0)) }
        }
        let edge: CFString = look.outlineSize > 0 ? kCMTextMarkupCharacterEdgeStyle_Uniform
            : look.shadowSize > 0 ? kCMTextMarkupCharacterEdgeStyle_DropShadow
            : kCMTextMarkupCharacterEdgeStyle_None
        var attributes: [String: Any] = [
            kCMTextMarkupAttribute_ForegroundColorARGB as String: argb(look.color),
            kCMTextMarkupAttribute_CharacterBackgroundColorARGB as String: argb(look.box ? look.backColor : .clear),
            kCMTextMarkupAttribute_BackgroundColorARGB as String: argb(.clear),
            kCMTextMarkupAttribute_CharacterEdgeStyle as String: edge as String,
        ]
        if look.bold { attributes[kCMTextMarkupAttribute_BoldStyle as String] = true }
        if let family = look.fontFamily { attributes[kCMTextMarkupAttribute_FontFamilyName as String] = family }
        return AVTextStyleRule(textMarkupAttributes: attributes).map { [$0] } ?? []
    }
}

/// Whether the window can be offered and started by itself, apart from AVKit.
struct PictureInPicturePolicy {
    var supported: Bool
    var hasMedia: Bool
    var playing: Bool
    var sourceAvailable: Bool
    var automaticEnabled: Bool

    var prepares: Bool { supported && hasMedia && sourceAvailable }
    var automatic: Bool { prepares && playing && automaticEnabled }
    /// Closing the window by its own button pauses, as other apps do; going back to the app doesn't.
    static func pausesWhenStopped(wasActive: Bool, restoring: Bool) -> Bool { wasActive && !restoring }
}

/**
 * Sends the app to the background, as pressing Home does: UIApplication's own `suspend` action, sent
 * through the responder chain by a selector of the same name (`URLSessionTask`'s), as the Apple TV
 * app's AppSupport.swift does. Undocumented: a future iOS could ignore it, which leaves the app in front.
 */
@MainActor
func suspendApp() {
    UIControl().sendAction(#selector(URLSessionTask.suspend), to: UIApplication.shared, for: nil)
}
