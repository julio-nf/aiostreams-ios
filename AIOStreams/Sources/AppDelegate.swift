import AVFoundation
import UIKit
import UserNotifications

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    /// Which way the screen may turn; full screen holds it in landscape.
    static var orientations: UIInterfaceOrientationMask = .allButUpsideDown

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        // Sound plays with the ringer switch on silent, and on in the background.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        AppLog.info("app", "started \(AppInfo.version) on \(AppInfo.deviceModel) iOS \(UIDevice.current.systemVersion)")
        // The subtitle font file kept at an earlier launch, which iOS forgot as the app quit.
        SubtitleFont.shared.restore()
        // Set before launch ends, so a tap that launched the app reaches it too.
        UNUserNotificationCenter.current().delegate = DownloadStatus.shared
        return true
    }

    /// Background downloads finished or need attention while the app was closed: the queue takes
    /// their events and calls this when it has handled them.
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        guard identifier == DownloadQueue.sessionID else { return completionHandler() }
        DownloadQueue.shared.backgroundCompletion = completionHandler
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        AppDelegate.orientations
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Default", sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private var root: RootViewController?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        let root = RootViewController()
        window.rootViewController = root
        window.backgroundColor = .black
        window.makeKeyAndVisible()
        self.window = window
        self.root = root
        // An `aiostreams://` link that started the app waits for the page to ask for it.
        for context in connectionOptions.urlContexts {
            root.openLink(context.url)
        }
        DownloadStatus.shared.openLink = { [weak root] url in root?.openLink(url) }
        noteOpened("launch", activities: connectionOptions.userActivities)
    }

    /**
     * Where the app was opened from, while a download card is up. iOS gives the card no link of its
     * own to open, so this logs what a tap on it hands the app, and opens the downloads page for an
     * activity that names the card's task.
     */
    private func noteOpened(_ how: String, activities: Set<NSUserActivity>) {
        let card = DownloadStatus.shared.cardShown
        guard card || !activities.isEmpty else { return }
        let types = activities.map(\.activityType).sorted()
        AppLog.info("app", "opened (\(how)), download card \(card ? "up" : "not up"), activities: \(types.isEmpty ? "none" : types.joined(separator: ", "))")
        if types.contains(where: { $0.contains(".downloads.") || $0.localizedCaseInsensitiveContains("ContinuedProcessing") }) {
            DownloadStatus.shared.openDownloads("download card tapped")
        }
    }

    func scene(_ scene: UIScene, willContinueUserActivityWithType userActivityType: String) {
        AppLog.info("app", "opening for activity \(userActivityType)")
    }

    func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
        noteOpened("activity", activities: [userActivity])
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        for context in URLContexts {
            root?.openLink(context.url)
        }
    }

    /// Time iOS gives the app after it leaves the screen, so the page finishes what it's doing,
    /// above all a download's version search, which hands the file to the background downloader.
    /// A search cut off all the same is tried again as the app comes back (web/ios-host.patch).
    private var finishing: UIBackgroundTaskIdentifier = .invalid

    func sceneDidEnterBackground(_ scene: UIScene) {
        endFinishing()
        finishing = UIApplication.shared.beginBackgroundTask(withName: "Finish the page's work") { [weak self] in
            self?.endFinishing()
        }
    }

    func sceneWillEnterForeground(_ scene: UIScene) {
        endFinishing()
        noteOpened("foreground", activities: [])
    }

    private func endFinishing() {
        guard finishing != .invalid else { return }
        UIApplication.shared.endBackgroundTask(finishing)
        finishing = .invalid
    }
}
