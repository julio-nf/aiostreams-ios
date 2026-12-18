import BackgroundTasks
import UIKit
import UserNotifications

/**
 * Downloads outside the page: iOS's own progress card while they run (iOS 26 and later), and a
 * notification when they finish or fail with the app away.
 *
 * The card is a continued processing task (`BGContinuedProcessingTask`), which iOS draws itself, so
 * there's no widget extension and no extra App ID to sign. It also keeps the app running, so the
 * background session's progress keeps reaching it and the card shows real numbers. The transfers
 * themselves stay in that session: if iOS ends the task (low on resources, or the person cancels the
 * card), the downloads carry on and only the card goes.
 *
 * Without the task, iOS wakes the app only when a transfer ends, which is when the notification goes.
 */
@MainActor
final class DownloadStatus: NSObject {
    static let shared = DownloadStatus()

    // MARK: - Notifications

    /// Asked once, as the first download starts, not at launch.
    func askForNotifications() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else {
                AppLog.info("downloads", "notifications: already decided (\(settings.authorizationStatus.rawValue)), not asking")
                return
            }
            AppLog.info("downloads", "notifications: asking")
            center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                AppLog.info("downloads", "notifications \(granted ? "allowed" : "refused")")
            }
        }
    }

    private var finished: [String] = []
    private var failed: [String] = []
    private var flush: Task<Void, Never>?
    /// Time to post before iOS suspends the app again, after it woke the app for finished transfers.
    private var posting: UIBackgroundTaskIdentifier = .invalid

    /// A download finished. iOS may wake the app once for several, so they're gathered into one notification.
    func didFinish(_ title: String) {
        finished.append(title)
        schedule()
    }

    func didFail(_ title: String) {
        failed.append(title)
        schedule()
    }

    private func schedule() {
        if posting == .invalid {
            posting = UIApplication.shared.beginBackgroundTask(withName: "Post download notifications") { [weak self] in
                self?.post()
            }
        }
        flush?.cancel()
        flush = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            self?.post()
        }
    }

    private func post() {
        let done = finished, broken = failed
        finished = []
        failed = []
        defer {
            if posting != .invalid {
                UIApplication.shared.endBackgroundTask(posting)
                posting = .invalid
            }
        }
        // Posted with the app on screen too, which shows it as a banner (`willPresent`): the page may be
        // on anything but the downloads list, and Prime Video does the same.
        if !done.isEmpty {
            let title = done.count == 1
                ? String(localized: "Downloaded")
                : String(format: String(localized: "%lld downloads finished"), done.count)
            notify(id: "downloads-done", title: title, body: done.joined(separator: ", "))
        }
        if !broken.isEmpty {
            let title = broken.count == 1
                ? String(localized: "Download failed")
                : String(format: String(localized: "%lld downloads failed"), broken.count)
            notify(id: "downloads-failed", title: title, body: broken.joined(separator: ", "))
        }
    }

    /// The page's downloads list, which a tap on a download notification opens (web/ios-host.patch).
    static let downloadsLink = URL(string: "aiostreams://downloads")!

    /// Opens a link in the page; until the scene sets it, a tap waits in `openPending`.
    var openLink: ((URL) -> Void)? {
        didSet {
            guard openPending, let openLink else { return }
            openPending = false
            openLink(Self.downloadsLink)
        }
    }
    private var openPending = false

    func openDownloads(_ why: String) {
        AppLog.info("downloads", "opening the downloads page: \(why)")
        if let openLink { openLink(Self.downloadsLink) } else { openPending = true }
    }

    private func notify(id: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.threadIdentifier = "downloads"
        // Its own ID each time, so a later batch doesn't replace an earlier one unread.
        let request = UNNotificationRequest(identifier: "\(id)-\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error { AppLog.warn("downloads", "notification: \(error.localizedDescription)") }
        }
    }

    // MARK: - The progress card (iOS 26 and later)

    /// The running task, as `AnyObject` so the class needs no iOS 26 availability.
    private var task: AnyObject?
    /// The request's identifier while it's submitted and hasn't started, or has.
    private var taskID: String?
    /// A card is up: submitted, running or held.
    var cardShown: Bool { taskID != nil || task != nil }
    /// The downloads the card has shown, by ID: it ends as done only if all of them finished, not when the
    /// last was paused or cancelled, which iOS would show as complete.
    private var covered: Set<String> = []
    /// The downloads this card has shown, finished ones included, which its bar keeps counting.
    var covering: Set<String> { covered }
    /// When the card's bar last changed, for the log when the card ends.
    private var lastUpdate: Date?
    /// When the card's bytes last went up, and how many there were then.
    private var lastMoved: Date?
    private var lastBytes: Int64 = 0
    /**
     * Stop on the card cancels these downloads (DownloadQueue). iOS calls the same handler for Stop and
     * for ending a card itself, but in practice ends one itself for showing no progress (Apple DTS,
     * developer forums thread 818623), so a card that ends while bytes are moving was stopped.
     */
    var onStop: (([String]) -> Void)?
    /**
     * Bytes moved this recently means the downloads were running when the card ended. Under iOS's own
     * limit for a card showing no progress, about 30 s as developers measure it (Apple doesn't publish
     * it): sooner than that, iOS had no reason of its own to end it.
     */
    private static let movingWithin: TimeInterval = 25
    /// A held card (paused, or waiting for Wi-Fi) is closed this long after it stops moving, quietly,
    /// before iOS ends it for showing no progress, which it shows as a failure.
    private static let heldFor: UInt64 = 20
    private var heldClose: Task<Void, Never>?
    /// What the card shows now: the downloads downloading, or the held ones while it's held. Stop cancels these.
    private var shown: Set<String> = []
    /// The card shows held downloads (Paused, Waiting for Wi-Fi). It closes itself before iOS's own limit
    /// for showing no progress, so ending while held can only be Stop.
    private var held = false

    /**
     * Downloads started from a tap: the card is asked for now, as iOS only grants it for work the
     * person just started with the app on screen. One card covers the whole queue.
     */
    func downloadsStarted(title: String) {
        guard #available(iOS 26.0, *) else {
            AppLog.info("downloads", "progress card: needs iOS 26")
            return
        }
        guard taskID == nil else { return }
        guard UIApplication.shared.applicationState == .active else {
            AppLog.info("downloads", "progress card: not asked, the app isn't on screen")
            return
        }
        guard let id = Self.newTaskID() else {
            AppLog.warn("downloads", "progress card: no `.downloads.*` pattern in BGTaskSchedulerPermittedIdentifiers")
            return
        }
        // A handler for this one ID: a handler for the wildcard isn't matched to the IDs it covers
        // (Apple developer forums, thread 799126), and the same ID can't be registered twice.
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { task in
            MainActor.assumeIsolated { self.began(task, id: id) }
        }
        guard registered else {
            AppLog.warn("downloads", "progress card: iOS refused to register \(id)")
            return
        }
        let request = BGContinuedProcessingTaskRequest(identifier: id, title: title,
                                                       subtitle: String(localized: "Starting…"))
        // Now or not at all: a card that turns up later, for downloads already half done, would only confuse.
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
            taskID = id
            AppLog.info("downloads", "progress card: asked for \(id)")
        } catch {
            // notPermitted (3) here usually means the ID doesn't start with the bundle ID, as after a
            // sideloading tool renamed the bundle.
            let code = (error as NSError).code
            AppLog.warn("downloads", "progress card: iOS refused \(id) (code \(code), bundle "
                + "\(Bundle.main.bundleIdentifier ?? "?")): \(error.localizedDescription)")
        }
    }

    @available(iOS 26.0, *)
    private func began(_ task: BGTask, id: String) {
        guard let task = task as? BGContinuedProcessingTask, taskID == id else {
            task.setTaskCompleted(success: false)
            return
        }
        self.task = task
        // Ended by iOS, or by the person cancelling the card: the downloads go on in the background
        // session, only the card stops. (iOS doesn't say which of the two ended it.)
        task.expirationHandler = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                let moving = self.lastMoved.map { Date().timeIntervalSince($0) < Self.movingWithin } ?? false
                let ago = { (date: Date?) in date.map { "\(Int(Date().timeIntervalSince($0))) s ago" } ?? "never" }
                AppLog.info("downloads", "progress card ended by iOS or Stop: bar at \(task.progress.completedUnitCount) of "
                    + "\(task.progress.totalUnitCount) bytes, bytes last moved \(ago(self.lastMoved)), "
                    + "bar last set \(ago(self.lastUpdate)), \(self.held ? "held" : "not held")")
                if moving || self.held, !self.shown.isEmpty {
                    let ids = Array(self.shown)
                    AppLog.info("downloads", "progress card stopped while downloading; cancelling \(ids.count)")
                    // Ended as done, as Apple suggests for a cancel, so iOS shows no failure.
                    self.endTask(success: true)
                    self.onStop?(ids)
                } else {
                    AppLog.info("downloads", "progress card ended with nothing moving for \(Int(Self.movingWithin)) s; iOS may have ended it, downloads stay")
                    self.endTask(success: false)
                }
            }
        }
        AppLog.info("downloads", "progress card shown")
    }

    /**
     * The queue's progress: what's downloading or waiting to, as one bar. Called with the page's
     * progress reports, about twice a second while something downloads.
     */
    func update(ids: [String], titles: [String], bytes: Int64, total: Int64) {
        guard #available(iOS 26.0, *), let task = task as? BGContinuedProcessingTask else { return }
        covered.formUnion(ids)
        if !ids.isEmpty {
            shown = Set(ids)
            held = false
        }
        if bytes > lastBytes {
            lastMoved = Date()
            heldClose?.cancel()
            heldClose = nil
        }
        if bytes < lastBytes {
            AppLog.warn("downloads", "progress card: bar went back from \(lastBytes) to \(bytes) bytes")
        }
        lastBytes = bytes
        lastUpdate = Date()
        task.progress.totalUnitCount = max(total, bytes, 1)
        task.progress.completedUnitCount = bytes
        guard !titles.isEmpty else { return }
        let title = titles.count == 1
            ? titles[0]
            : String(format: String(localized: "Downloading %lld titles"), titles.count)
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        let subtitle = total > 0
            ? String(format: String(localized: "%@ of %@"), size, ByteCountFormatter.string(fromByteCount: total, countStyle: .file))
            : size
        task.updateTitle(title, subtitle: subtitle)
    }

    /**
     * Nothing downloads, but downloads the card showed are held, paused or waiting for Wi-Fi: it stays,
     * frozen, says which, and picks up again as they go on. Otherwise, as `downloadsStopped`. iOS ends a
     * card that shows no progress for about 30 s, as a failure, so the app closes a held one itself
     * after `heldFor`; going on with the app on screen asks for a new one.
     */
    func downloadsHeld(ids: [String], titles: [String], bytes: Int64, total: Int64, done: Set<String>,
                       waitingForWiFi: Bool) {
        guard #available(iOS 26.0, *) else { return }
        guard let task = task as? BGContinuedProcessingTask, !covered.isDisjoint(with: ids) else {
            return downloadsStopped(done: done)
        }
        shown = Set(ids)
        held = true
        task.progress.totalUnitCount = max(total, bytes, 1)
        task.progress.completedUnitCount = bytes
        let title = titles.count == 1
            ? titles[0]
            : String(format: String(localized: "Downloading %lld titles"), titles.count)
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        let amount = total > 0
            ? String(format: String(localized: "%@ of %@"), size, ByteCountFormatter.string(fromByteCount: total, countStyle: .file))
            : size
        let state = waitingForWiFi ? String(localized: "Waiting for Wi-Fi · %@") : String(localized: "Paused · %@")
        task.updateTitle(title, subtitle: String(format: state, amount))
        if heldClose == nil {
            heldClose = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: Self.heldFor * 1_000_000_000)
                guard !Task.isCancelled, let self, self.heldClose != nil else { return }
                AppLog.info("downloads", "progress card closed after \(Self.heldFor) s held, before iOS would end it as failed")
                // Done rather than failed, as Apple suggests for work the person stopped, so iOS shows no failure.
                self.endTask(success: true)
            }
        }
    }

    /// Nothing is downloading any more: the card goes, or the request is withdrawn if it never started.
    /// It ends as done only if every download it showed is among `done`.
    func downloadsStopped(done: Set<String>) {
        guard #available(iOS 26.0, *) else { return }
        endTask(success: !covered.isEmpty && covered.isSubset(of: done))
    }

    @available(iOS 26.0, *)
    private func endTask(success: Bool) {
        if let task = task as? BGContinuedProcessingTask {
            if success { task.progress.completedUnitCount = task.progress.totalUnitCount }
            task.setTaskCompleted(success: success)
        } else if let taskID {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskID)
        }
        task = nil
        taskID = nil
        covered = []
        shown = []
        held = false
        heldClose?.cancel()
        heldClose = nil
        lastMoved = nil
        lastBytes = 0
        lastUpdate = nil
    }

    /**
     * A new identifier under the pattern the app declares (`BGTaskSchedulerPermittedIdentifiers`), read
     * back from the Info.plist rather than built from the bundle ID: a sideloading tool that renames the
     * bundle leaves the declared pattern as it was.
     */
    private static func newTaskID() -> String? {
        let declared = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]
        guard let pattern = declared?.first(where: { $0.hasSuffix(".downloads.*") }) else { return nil }
        return String(pattern.dropLast()) + UUID().uuidString
    }
}

// MARK: - Taps on a download notification

extension DownloadStatus: UNUserNotificationCenterDelegate {
    /// A download notification shows as a banner with the app open too; any other keeps iOS's default.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let downloads = notification.request.content.threadIdentifier == "downloads"
        completionHandler(downloads ? [.banner, .list, .sound] : [])
    }

    /// A tap on a "Downloaded" or "Download failed" notification opens the downloads page.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let thread = response.notification.request.content.threadIdentifier
        let tapped = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        Task { @MainActor in
            if thread == "downloads", tapped { DownloadStatus.shared.openDownloads("notification tapped") }
            completionHandler()
        }
    }
}
