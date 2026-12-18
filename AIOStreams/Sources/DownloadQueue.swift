import Foundation
import Network
import UIKit

/**
 * The page's downloads, as the Android and desktop apps' queues keep them (upstream
 * `packages/android/downloads`): the page hands over files to fetch and texts to write, and the
 * queue reports `download-state` and `download-progress` back. Videos go through a background
 * URLSession, so they carry on while the app is closed and resume from where they stopped;
 * subtitles and art come beside them and never cost the video. The queue outlives the app.
 *
 * Ported from the 9pbpsvr6f9-alt/aiostreams-ios fork.
 */
@MainActor
final class DownloadQueue: NSObject {
    static let shared = DownloadQueue()

    struct SpecFile: Codable {
        let url: String
        let path: String
        let kind: String
        var headers: [String: String]?
    }

    struct SpecText: Codable {
        let path: String
        let text: String
    }

    struct Spec: Codable {
        let id: String
        let title: String
        let versionId: String
        let files: [SpecFile]
        var texts: [SpecText]?
    }

    enum State: String, Codable {
        case queued, downloading, paused, failed, done
    }

    struct Job: Codable {
        var spec: Spec
        var state: State = .queued
        var bytes: Int64 = 0
        var total: Int64?
        var error: String?
        /// Bytes of the job's earlier videos, where it has more than one.
        var finished: Int64 = 0
        /// The mobile data rule its transfer was made with, which its resume data keeps. nil from before it
        /// was saved, so a queue saved then still loads.
        var startedCellular: Bool? = nil
    }

    private struct Saved: Codable {
        var concurrent = 2
        var wifiOnly = true
        /// Downloads that may use a cellular network while `wifiOnly` holds the rest.
        var cellular: [String] = []
        var jobs: [Job] = []
        /// Downloads cancelled by Stop on iOS's progress card, so a page that missed being told and adds
        /// them back as lost is told again instead. Optional, so a queue saved before it still loads.
        var cancelledByCard: [String]? = nil
    }

    /// Messages for the page.
    var send: (([String: Any]) -> Void)?
    /// iOS's handler for background transfer events that relaunched the app.
    var backgroundCompletion: (() -> Void)?

    nonisolated let folder: URL
    nonisolated let incoming: URL
    private let stateFile: URL
    private var saved = Saved()
    private var running: [String: URLSessionDownloadTask] = [:]
    private var extras: [String: Task<Void, Never>] = [:]
    /// Tasks cancelled on purpose (pause, a network change, removal), not failed.
    private var stopping: Set<String> = []
    /// Stopped transfers whose resume data iOS hasn't handed over yet: they don't start again until it has,
    /// or they'd start over from nothing and the late resume data would go stale.
    private var awaitingResume: Set<String> = []
    /// Cancels by iOS in a row with no bytes between, by download: past `systemCancelLimit` it fails, so a
    /// download iOS keeps cancelling says so instead of going back in the queue for ever.
    private var systemCancels: [String: Int] = [:]
    /// Downloads resumed from resume data whose rule the app changed, until bytes arrive: if iOS fails one,
    /// it starts over by itself rather than show as failed.
    private var rewrittenResume: Set<String> = []
    private static let systemCancelLimit = 3
    /// A transfer's own failure (an HTTP error, a file that would not move), noted by the delegate
    /// before its completion arrives; locked, as the two callbacks reach the queue in either order.
    private nonisolated let failures = Failures()
    private var speeds: [String: (since: TimeInterval, from: Int64, value: Int64)] = [:]
    private var expensive = false
    /// The network is mobile data or a hotspot, not just Wi-Fi in Low Data Mode: a held download waits for Wi-Fi.
    private var metered = false
    private var restored = false
    /// The first network report has come: until then nothing starts, as a Wi-Fi-only download started on
    /// mobile data before it would sit at 0 B.
    private var networkKnown = false
    private let monitor = NWPathMonitor()
    private var timer: Timer?
    private let small: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 30
        return URLSession(configuration: configuration)
    }()
    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.waitsForConnectivity = true
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    static let sessionID = "io.github.aiostreams-ios.downloads"
    private static let maxConcurrent = 4

    private override init() {
        let support = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                     appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        var folder = support.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Episodes can be many gigabytes: never in iCloud backups.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        self.folder = folder
        incoming = support.appendingPathComponent("Downloads-incoming", isDirectory: true)
        try? FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        stateFile = support.appendingPathComponent("downloads.json")
        super.init()
        DownloadStatus.shared.onStop = { [weak self] ids in self?.cancelFromCard(ids) }
        if let data = try? Data(contentsOf: stateFile),
           let loaded = try? JSONDecoder().decode(Saved.self, from: data) {
            saved = loaded
        }
        for i in saved.jobs.indices where saved.jobs[i].state == .downloading { saved.jobs[i].state = .queued }
        monitor.pathUpdateHandler = { [weak self] path in
            // Mobile data with no Wi-Fi counts too: behind some VPNs the path reads as the tunnel, not
            // expensive, and a Wi-Fi-only download started there sat at 0 B, as iOS kept it off cellular.
            let kinds = path.availableInterfaces.map(\.type)
            let cellularOnly = kinds.contains(.cellular) && !kinds.contains(.wifi) && !kinds.contains(.wiredEthernet)
            let metered = path.isExpensive || cellularOnly
            let costly = metered || path.isConstrained
            let names = kinds.map { "\($0)" }.joined(separator: ", ")
            AppLog.info("downloads", "network: \(path.status), interfaces [\(names)], expensive \(path.isExpensive), "
                + "Low Data Mode \(path.isConstrained); Only on Wi-Fi holds downloads: \(costly)")
            Task { @MainActor in self?.networkChanged(expensive: costly, metered: metered) }
        }
        monitor.start(queue: DispatchQueue(label: "downloads.network"))
        // Transfers a previous launch started may still be running in the background.
        session.getAllTasks { tasks in
            let found = tasks.compactMap { task -> (String, Int, URLSessionDownloadTask)? in
                guard let download = task as? URLSessionDownloadTask,
                      let (id, index) = Self.parse(task.taskDescription) else { task.cancel(); return nil }
                return (id, index, download)
            }
            Task { @MainActor in self.reattach(found) }
        }
    }

    // MARK: - The page's messages

    /// False for a message that isn't about downloads.
    func handle(_ type: String, _ message: [String: Any]) -> Bool {
        switch type {
        case "download-add": add(message["jobs"])
        case "download-control":
            guard let id = message["id"] as? String else { return true }
            switch message["action"] as? String {
            case "pause": pause(id)
            case "resume":
                change(id, from: [.paused], to: .queued)
                startedByTap()
            case "retry":
                change(id, from: [.failed], to: .queued)
                startedByTap()
            default: break
            }
        case "download-remove":
            guard let id = message["id"] as? String else { return true }
            remove(id, files: JSON.flag(message["files"]) == true)
        case "download-list": changed()
        case "download-config":
            let concurrent = Int(JSON.number(message["concurrent"]) ?? 2)
            let wifiOnly = JSON.flag(message["wifiOnly"]) ?? true
            saved.concurrent = min(max(concurrent, 1), Self.maxConcurrent)
            if saved.wifiOnly != wifiOnly {
                saved.wifiOnly = wifiOnly
                restartMismatched()
            }
            changed()
        case "download-cellular":
            // Smart downloads' cellular allowance, by download id.
            saved.cellular = JSON.strings(message["ids"])
            restartMismatched()
            changed()
        default: return false
        }
        return true
    }

    /// A finished download's video or subtitle, which playback may open.
    func localFile(_ text: String) -> URL? {
        guard DownloadPlaces.isInside(folder, text) else { return nil }
        let path = text.hasPrefix("file://") ? (URL(string: text)?.path ?? "") : text
        let url = URL(fileURLWithPath: path)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - The queue

    private func add(_ value: Any?) {
        guard let raw = value, JSONSerialization.isValidJSONObject(raw),
              let data = try? JSONSerialization.data(withJSONObject: raw),
              let specs = try? JSONDecoder().decode([Spec].self, from: data) else { return }
        let cancelled = specs.map(\.id).filter { (saved.cancelledByCard ?? []).contains($0) }
        if !cancelled.isEmpty { send?(["type": "download-removed", "ids": cancelled]) }
        for spec in specs where !saved.jobs.contains(where: { $0.spec.id == spec.id }) && !cancelled.contains(spec.id) {
            do {
                try check(spec)
                saved.jobs.append(Job(spec: spec))
            } catch {
                AppLog.warn("downloads", "download \(spec.id): \(error.localizedDescription)")
                send?(["type": "error", "message": "Can't download \(spec.title): \(error.localizedDescription)"])
            }
        }
        changed()
        startedByTap()
    }

    /// The person started or resumed downloads: the notification prompt the first time, whether or not
    /// one can start yet (held for Wi-Fi, say), and iOS's progress card once one runs (DownloadStatus).
    private func startedByTap() {
        DownloadStatus.shared.askForNotifications()
        cardIfRunning()
    }

    /// iOS's progress card, for downloads running with the app on screen: as they're started, and as
    /// held ones start (Wi-Fi back) while the person is in the app.
    private func cardIfRunning() {
        guard let first = saved.jobs.first(where: { $0.state == .downloading }) else {
            AppLog.info("downloads", "progress card: not yet, nothing is downloading")
            return
        }
        DownloadStatus.shared.downloadsStarted(title: first.spec.title)
    }

    private func check(_ spec: Spec) throws {
        let idOK = !spec.id.isEmpty && spec.id.count <= 64
            && spec.id.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }
        guard idOK else { throw DownloadPlaces.Refused(message: "bad id") }
        for file in spec.files {
            guard let scheme = URL(string: file.url)?.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
                throw DownloadPlaces.Refused(message: "only http(s) addresses")
            }
            _ = try DownloadPlaces.place(folder, file.path)
        }
        for text in spec.texts ?? [] { _ = try DownloadPlaces.place(folder, text.path) }
    }

    private func index(_ id: String) -> Int? { saved.jobs.firstIndex { $0.spec.id == id } }

    private func change(_ id: String, from: Set<State>, to state: State) {
        guard let i = index(id), from.contains(saved.jobs[i].state) else { return }
        saved.jobs[i].state = state
        saved.jobs[i].error = nil
        changed()
    }

    private func pause(_ id: String) {
        guard let i = index(id), saved.jobs[i].state != .done else { return }
        stop(id, keepingResume: true)
        saved.jobs[i].state = .paused
        changed()
    }

    /**
     * Stop on iOS's progress card: the downloads it shows are cancelled, files and all: those downloading,
     * or, on a card that says Paused or Waiting for Wi-Fi, the held ones. Not one that dropped off the card
     * earlier, as one paused while others went on. The page is told first (`download-removed`, web/ios-host.patch), or the state that follows
     * would leave them out and the page would add them back as lost.
     */
    private func cancelFromCard(_ ids: [String]) {
        let open = ids.filter { id in
            index(id).map { [.downloading, .queued, .paused].contains(saved.jobs[$0].state) } ?? false
        }
        guard !open.isEmpty else { return }
        saved.cancelledByCard = Array(((saved.cancelledByCard ?? []) + open).suffix(50))
        send?(["type": "download-removed", "ids": open])
        for id in open { remove(id, files: true) }
    }

    private func remove(_ id: String, files: Bool) {
        guard let i = index(id) else { return }
        let job = saved.jobs.remove(at: i)
        awaitingResume.remove(id)
        stop(id, keepingResume: false)
        try? FileManager.default.removeItem(at: resumeFile(id))
        saved.cellular.removeAll { $0 == id }
        if files { deleteFiles(of: job) }
        changed()
    }

    /// Whether the job may download on the network there is now.
    private func mayRun(_ id: String) -> Bool {
        !saved.wifiOnly || !expensive || saved.cellular.contains(id)
    }

    /// Whether the job's requests may use a cellular or other costly network.
    private func mayUseCellular(_ id: String) -> Bool {
        !saved.wifiOnly || saved.cellular.contains(id)
    }

    private func networkChanged(expensive costly: Bool, metered: Bool) {
        let first = !networkKnown
        networkKnown = true
        guard first || costly != expensive || metered != self.metered else { return }
        expensive = costly
        self.metered = metered
        changed()
    }

    /// Running transfers whose requests were made under other network rules start again.
    /**
     * Restarts, under the rule it has now, a transfer whose request keeps it off mobile data it may use:
     * only while the network is costly, where that holds it. On Wi-Fi the rule changes nothing, and a
     * restart there only cost time (or everything fetched, where its resume data couldn't take the rule);
     * should the network turn costly later, `changed` restarts it then.
     */
    private func restartMismatched() {
        guard expensive else { return }
        for (id, task) in running where mayUseCellular(id) {
            guard task.originalRequest?.allowsCellularAccess == false
                    || task.originalRequest?.allowsExpensiveNetworkAccess == false,
                  let i = index(id) else { continue }
            AppLog.info("downloads", "download \(id): may use mobile data now; restarting under that rule")
            stop(id, keepingResume: true)
            saved.jobs[i].state = .queued
        }
    }

    /// Starts what may run, holds what may not, saves the queue and tells the page.
    private func changed() {
        if restored && networkKnown {
            restartMismatched()
            for (id, _) in running where !mayRun(id) {
                stop(id, keepingResume: true)
                if let i = index(id) { saved.jobs[i].state = .queued }
            }
            var free = saved.concurrent - running.count
            var started = false
            for job in saved.jobs where free > 0 && job.state == .queued && running[job.spec.id] == nil
                && !awaitingResume.contains(job.spec.id) && mayRun(job.spec.id) {
                start(job.spec.id)
                free -= 1
                started = true
            }
            if started, UIApplication.shared.applicationState == .active { cardIfRunning() }
        }
        save()
        send?(stateMessage())
        updateTimer()
    }

    private func start(_ id: String) {
        guard let i = index(id) else { return }
        saved.jobs[i].state = .downloading
        saved.jobs[i].error = nil
        let spec = saved.jobs[i].spec
        writeTexts(spec)
        if extras[id] == nil {
            let files = spec.files.filter { $0.kind != "video" }
            let folder = self.folder
            let small = self.small
            extras[id] = Task.detached(priority: .utility) {
                await Self.fetchExtras(files, into: folder, session: small, id: id)
            }
        }
        startVideo(id, index: 0)
    }

    private func writeTexts(_ spec: Spec) {
        for text in spec.texts ?? [] {
            guard let file = try? DownloadPlaces.place(folder, text.path),
                  !FileManager.default.fileExists(atPath: file.path) else { continue }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? text.text.write(to: file, atomically: true, encoding: .utf8)
        }
    }

    /// Subtitles and art, beside the video; one missing never costs the download.
    private nonisolated static func fetchExtras(_ files: [SpecFile], into folder: URL, session: URLSession, id: String) async {
        for file in files {
            guard !Task.isCancelled, let url = URL(string: file.url),
                  let target = try? DownloadPlaces.place(folder, file.path),
                  !FileManager.default.fileExists(atPath: target.path) else { continue }
            var request = URLRequest(url: url)
            for (name, value) in file.headers ?? [:] { request.setValue(value, forHTTPHeaderField: name) }
            do {
                let (data, response) = try await session.data(for: request)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    throw DownloadPlaces.Refused(message: "HTTP \(http.statusCode)")
                }
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: target, options: .atomic)
            } catch {
                AppLog.warn("downloads", "download \(id): skipped \(file.path): \(error.localizedDescription)")
            }
        }
    }

    private func videos(_ id: String) -> [SpecFile] {
        index(id).map { saved.jobs[$0].spec.files.filter { $0.kind == "video" } } ?? []
    }

    private func startVideo(_ id: String, index position: Int) {
        let files = videos(id)
        guard position < files.count else { return finishJob(id) }
        let file = files[position]
        guard let target = try? DownloadPlaces.place(folder, file.path) else { return fail(id, "bad file name") }
        if FileManager.default.fileExists(atPath: target.path) { return startVideo(id, index: position + 1) }
        guard let url = URL(string: file.url) else { return fail(id, "bad address") }
        var request = URLRequest(url: url)
        for (name, value) in file.headers ?? [:] { request.setValue(value, forHTTPHeaderField: name) }
        let cellular = mayUseCellular(id)
        request.allowsExpensiveNetworkAccess = cellular
        request.allowsCellularAccess = cellular
        request.allowsConstrainedNetworkAccess = cellular
        let task: URLSessionDownloadTask
        if let data = try? Data(contentsOf: resumeFile(id)) {
            try? FileManager.default.removeItem(at: resumeFile(id))
            // Resume data carries the request it was made with, mobile data rule included, and a task made
            // from it ignores `request`: a download stopped on Wi-Fi with Only on Wi-Fi on stayed off mobile
            // data after the setting was turned off, and sat waiting. Under the same rule (a relaunch, a force
            // quit, a pause) it's used as it is. Under another, the rule is set again in it; resume data that
            // can't be read that way starts over rather than wait. A transfer from before the rule was kept
            // resumes as it is.
            let before = index(id).flatMap { saved.jobs[$0].startedCellular }
            if before == nil || before == cellular {
                AppLog.info("downloads", "download \(id): resuming from \(Self.resumeOffset(data).map { "\($0)" } ?? "?") bytes in, "
                    + "same mobile data rule (\(before.map { $0 ? "allowed" : "not allowed" } ?? "not kept"))")
                task = session.downloadTask(withResumeData: data)
            } else if let ruled = Self.resumeData(data, cellular: cellular) {
                AppLog.info("downloads", "download \(id): resuming from \(Self.resumeOffset(data).map { "\($0)" } ?? "?") bytes in, "
                    + "mobile data \(cellular ? "allowed" : "not allowed")")
                rewrittenResume.insert(id)
                task = session.downloadTask(withResumeData: ruled)
            } else {
                AppLog.warn("downloads", "download \(id): couldn't set the mobile data rule in its resume data; starting over")
                task = session.downloadTask(with: request)
            }
        } else {
            AppLog.info("downloads", "download \(id): no resume data, starting from the beginning")
            task = session.downloadTask(with: request)
        }
        if let i = index(id) { saved.jobs[i].startedCellular = cellular }
        task.taskDescription = "\(id)#\(position)"
        running[id] = task
        task.resume()
    }

    /// How far in resume data says the transfer got (`NSURLSessionResumeBytesReceived`), for the log.
    private nonisolated static func resumeOffset(_ data: Data) -> Int64? {
        (readResume(data)?.dictionary["NSURLSessionResumeBytesReceived"] as? NSNumber)?.int64Value
    }

    /// How URLSession wrote resume data, so a rewrite goes back the same way.
    private enum ResumeForm {
        /// A keyed archive of the dictionary, its root under the name it had.
        case archive(key: String)
        /// The dictionary as a plain property list, as before iOS 12.
        case plist(PropertyListSerialization.PropertyListFormat)
    }

    /**
     * The name a keyed archive keeps its root object under (its `$top`): not always `root`
     * (`NSKeyedArchiveRootObjectKey`), as resume data on iOS 27.3 showed.
     */
    private nonisolated static func rootKey(_ data: Data) -> String {
        let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        let top = (plist as? [String: Any])?["$top"] as? [String: Any]
        return top?.keys.first ?? NSKeyedArchiveRootObjectKey
    }

    private nonisolated static func unarchive(_ data: Data) -> Any? {
        guard let reader = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        // The app's own resume data, written by URLSession.
        reader.requiresSecureCoding = false
        defer { reader.finishDecoding() }
        return reader.decodeObject(forKey: rootKey(data))
    }

    /// Resume data's dictionary, in either form, or nil.
    private nonisolated static func readResume(_ data: Data) -> (dictionary: NSMutableDictionary, form: ResumeForm)? {
        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let top = try? PropertyListSerialization.propertyList(
            from: data, options: .mutableContainersAndLeaves, format: &format) as? NSMutableDictionary
        else { return nil }
        guard top["$archiver"] != nil else { return (top, .plist(format)) }
        guard let root = unarchive(data) as? NSDictionary, let dictionary = root.mutableCopy() as? NSMutableDictionary
        else { return nil }
        return (dictionary, .archive(key: rootKey(data)))
    }

    /// What resume data looks like, without its values (they hold the address and its key), for the log.
    private nonisolated static func describeResume(_ data: Data) -> String {
        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let top = try? PropertyListSerialization.propertyList(from: data, options: [], format: &format) else {
            return "not a property list, starts \(data.prefix(8).map { String(format: "%02x", $0) }.joined())"
        }
        guard let dictionary = top as? [String: Any] else { return "a property list of \(type(of: top))" }
        let keys = dictionary.map { "\($0.key): \(type(of: $0.value))" }.sorted().joined(separator: ", ")
        return "format \(format.rawValue), keys [\(keys)], root under \"\(rootKey(data))\" decodes as \(unarchive(data).map { "\(type(of: $0))" } ?? "nothing")"
    }

    /**
     * `data` with its saved requests' mobile data flags set to `cellular`, or nil. Edited in place: the
     * archives are read as property lists and only those flags change. Decoding a saved request and
     * archiving it again did change its rule, but on iOS 27.3 the resumed transfer then failed at once
     * with -3003 (cannot write to file), as the round trip lost something iOS keeps in it. URLSession has
     * no other way to change a resumed task's request.
     */
    private nonisolated static func resumeData(_ data: Data, cellular: Bool) -> Data? {
        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let outer = try? PropertyListSerialization.propertyList(
            from: data, options: .mutableContainersAndLeaves, format: &format) as? NSMutableDictionary
        else {
            AppLog.warn("downloads", "resume data unread: \(describeResume(data))")
            return nil
        }
        var flags: Set<String> = []
        var requests = 0
        var unknown: Set<String> = []
        /// A saved request's archive with its flags set, counting what it found.
        func patch(_ value: Any) -> Data? {
            guard let archived = value as? Data, let (edited, found, fields) = patchedRequest(archived, cellular: cellular)
            else { return nil }
            requests += 1
            if found.isEmpty { unknown.formUnion(fields) } else { flags.formUnion(found) }
            return found.isEmpty ? nil : edited
        }
        if let objects = outer["$objects"] as? NSMutableArray {
            // A keyed archive: the saved requests are data among its objects, as bytes, or, being mutable
            // data (as on iOS 27.3), as a record holding the bytes under `NS.data`.
            for i in 0..<objects.count {
                if let record = objects[i] as? NSMutableDictionary, let bytes = record["NS.data"] {
                    if let edited = patch(bytes) { record["NS.data"] = edited }
                } else if let edited = patch(objects[i]) {
                    objects[i] = edited
                }
            }
        } else {
            // A plain property list: they're under their keys.
            for key in ["NSURLSessionResumeCurrentRequest", "NSURLSessionResumeOriginalRequest"] {
                if let value = outer[key], let edited = patch(value) { outer[key] = edited }
            }
        }
        guard !flags.isEmpty else {
            AppLog.warn("downloads", "resume data: \(requests) saved requests, no mobile data flag found; their fields: "
                + "[\(unknown.sorted().joined(separator: ", "))]")
            return nil
        }
        AppLog.info("downloads", "resume data: set \(flags.sorted().joined(separator: ", ")) in \(requests) saved requests")
        return try? PropertyListSerialization.data(fromPropertyList: outer, format: format, options: 0)
    }

    /**
     * A saved request's keyed archive with every stored flag named for mobile data (cellular, expensive,
     * constrained) set to `cellular`, the names it set, and all its field names; nil if it isn't a keyed
     * archive of a request.
     */
    private nonisolated static func patchedRequest(_ data: Data, cellular: Bool) -> (Data, Set<String>, Set<String>)? {
        var format = PropertyListSerialization.PropertyListFormat.binary
        guard let plist = try? PropertyListSerialization.propertyList(
                  from: data, options: .mutableContainersAndLeaves, format: &format) as? NSMutableDictionary,
              plist["$archiver"] != nil, let objects = plist["$objects"] as? NSMutableArray else { return nil }
        let classes = objects.compactMap { ($0 as? NSDictionary)?["$classname"] as? String }
        guard classes.contains(where: { $0.contains("URLRequest") }) else { return nil }
        var found: Set<String> = []
        var fields: Set<String> = []
        for case let object as NSMutableDictionary in objects {
            for case let key as String in object.allKeys where !key.hasPrefix("$") {
                fields.insert(key)
                let name = key.lowercased()
                guard name.contains("cellular") || name.contains("expensive") || name.contains("constrained"),
                      let number = object[key] as? NSNumber else { continue }
                // Of the type it was: a field stored as a number and written back as true or false crashed
                // iOS as it decoded the request (decodeIntForKey, on iOS 27.3).
                let isBool = CFGetTypeID(number) == CFBooleanGetTypeID()
                object[key] = isBool ? NSNumber(value: cellular) : NSNumber(value: cellular ? 1 : 0)
                found.insert(key)
            }
        }
        // allowsCellularAccess has no field of its own: it's a numbered slot of the request's properties
        // (`__nsurlrequest_proto_prop_obj_9` on iOS 27.3) pointing at a stored true or false. The slot is
        // pointed at a value of the rule asked for that the archive already holds for another property.
        if let slot = cellularSlot {
            let target = cellular ? slot.allowed : slot.denied
            let uids = archiveReferences(objects)
            for case let object as NSMutableDictionary in objects {
                guard let current = object[slot.key], let at = uidIndex(current), at < objects.count else { continue }
                if sameValue(objects[at], target) {
                    found.insert("allowsCellularAccess")
                } else if let to = uids.first(where: { $0.index < objects.count && sameValue(objects[$0.index], target) }) {
                    object[slot.key] = to.uid
                    found.insert("allowsCellularAccess")
                } else if target is NSNumber || target is NSString, let uid = makeReference(objects.count) {
                    // None held here: the value is added, and the slot pointed at it.
                    objects.add(target)
                    object[slot.key] = uid
                    found.insert("allowsCellularAccess")
                } else {
                    AppLog.warn("downloads", "resume data: \(slot.key) is \(type(of: objects[at])) \(objects[at]); "
                        + "wanted \(type(of: target)) \(target), none to point at")
                }
            }
        } else {
            AppLog.warn("downloads", "resume data: no slot for allowsCellularAccess found in a made-up request")
        }
        guard let edited = try? PropertyListSerialization.data(fromPropertyList: plist, format: format, options: 0)
        else { return nil }
        // iOS aborts the app if it can't decode resume data, so an edit it would refuse isn't handed over.
        if !found.isEmpty, !decodes(edited, cellular: cellular) {
            AppLog.warn("downloads", "resume data: the edited request didn't read back right (\(found.sorted().joined(separator: ", "))); "
                + "its fields: [\(fields.sorted().joined(separator: ", "))]")
            AppLog.warn("downloads", "resume data: where a request keeps allowsCellularAccess here: \(ruleDiff)")
            return nil
        }
        return (edited, found, fields)
    }

    /**
     * The slot of an archived request's properties that holds `allowsCellularAccess`, and the values it
     * points at when allowed and when not, learned from two requests to a made-up address differing only
     * in it, so a new iOS that moves it is followed.
     */
    private nonisolated static let cellularSlot: (key: String, allowed: Any, denied: Any)? = {
        func archive(_ cellular: Bool) -> [Any] {
            guard let url = URL(string: "https://example.invalid/a") else { return [] }
            let request = NSMutableURLRequest(url: url)
            request.allowsCellularAccess = cellular
            guard let data = try? NSKeyedArchiver.archivedData(withRootObject: request, requiringSecureCoding: true),
                  let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
            else { return [] }
            return plist["$objects"] as? [Any] ?? []
        }
        let on = archive(true), off = archive(false)
        for (a, b) in zip(on, off) {
            guard let a = a as? [String: Any], let b = b as? [String: Any] else { continue }
            for (key, value) in a where !key.hasPrefix("$") {
                guard let x = uidIndex(value), let other = b[key], let y = uidIndex(other), x != y,
                      x < on.count, y < off.count else { continue }
                return (key, on[x], off[y])
            }
        }
        return nil
    }()

    /**
     * An archive reference to object `index`. There's no public way to make one, so it's read out of a
     * binary property list holding just it, an array of one reference, built here by the published format.
     */
    private nonisolated static func makeReference(_ index: Int) -> Any? {
        guard index >= 0, index <= Int(UInt32.max) else { return nil }
        var bytes = Array("bplist00".utf8)
        bytes += [0xA1, 0x01]  // object 0, at 8: an array of 1, holding object 1
        bytes += [0x83] + withUnsafeBytes(of: UInt32(index).bigEndian, Array.init)  // object 1, at 10: a 4-byte reference
        let table = bytes.count
        bytes += [0x08, 0x0A]  // where the two objects start
        bytes += [UInt8](repeating: 0, count: 6) + [1, 1]  // trailer: offset and reference sizes
        bytes += withUnsafeBytes(of: UInt64(2).bigEndian, Array.init)  // objects
        bytes += withUnsafeBytes(of: UInt64(0).bigEndian, Array.init)  // the top object
        bytes += withUnsafeBytes(of: UInt64(table).bigEndian, Array.init)  // where the offset table starts
        let list = try? PropertyListSerialization.propertyList(from: Data(bytes), options: [], format: nil) as? [Any]
        guard let reference = list?.first, uidIndex(reference) == index else { return nil }
        return reference
    }

    /// The object index an archive reference points at, or nil if `value` isn't one.
    private nonisolated static func uidIndex(_ value: Any) -> Int? {
        let text = "\(value)"
        guard text.contains("CFKeyedArchiverUID"),
              let range = text.range(of: #"value = (\d+)"#, options: .regularExpression) else { return nil }
        return Int(text[range].filter(\.isNumber))
    }

    /// Every archive reference among `objects`, with the index it points at, to reuse one.
    private nonisolated static func archiveReferences(_ objects: NSArray) -> [(uid: Any, index: Int)] {
        var found: [(uid: Any, index: Int)] = []
        func visit(_ value: Any) {
            if let index = uidIndex(value) {
                found.append((value, index))
            } else if let dictionary = value as? NSDictionary {
                dictionary.allValues.forEach(visit)
            } else if let array = value as? NSArray {
                array.forEach(visit)
            }
        }
        objects.forEach(visit)
        return found
    }

    /// Whether two archived values are the same, true or false not taken for 1 or 0.
    private nonisolated static func sameValue(_ a: Any, _ b: Any) -> Bool {
        guard let a = a as? NSNumber, let b = b as? NSNumber else { return (a as? NSObject)?.isEqual(b) ?? false }
        let boolA = CFGetTypeID(a) == CFBooleanGetTypeID(), boolB = CFGetTypeID(b) == CFBooleanGetTypeID()
        return boolA == boolB && a == b
    }

    /**
     * Where an archived request keeps `allowsCellularAccess`, for the log: two requests to a made-up address,
     * differing only in it, are archived and compared object by object. On iOS 27.3 it wasn't a field named
     * for it, unlike `allowsExpensiveNetworkAccess` and `allowsConstrainedNetworkAccess`.
     */
    private nonisolated static let ruleDiff: String = {
        func objects(_ cellular: Bool) -> [Any] {
            guard let url = URL(string: "https://example.invalid/a") else { return [] }
            let request = NSMutableURLRequest(url: url)
            request.allowsCellularAccess = cellular
            guard let data = try? NSKeyedArchiver.archivedData(withRootObject: request, requiringSecureCoding: true),
                  let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
            else { return [] }
            return plist["$objects"] as? [Any] ?? []
        }
        /// A value as text, without the memory addresses that differ between any two archives.
        func text(_ value: Any?) -> String {
            guard let value else { return "none" }
            return "\(value)".replacingOccurrences(of: #"0x[0-9a-fA-F]+"#, with: "", options: .regularExpression)
        }
        let on = objects(true), off = objects(false)
        let className = { (objects: [Any], object: [String: Any]) -> String in
            let uid = text(object["$class"])
            guard let match = uid.range(of: #"value = (\d+)"#, options: .regularExpression),
                  let index = Int(uid[match].filter(\.isNumber)), index < objects.count
            else { return "?" }
            return ((objects[index] as? [String: Any])?["$classname"] as? String) ?? "?"
        }
        var out = ["\(on.count) and \(off.count) objects"]
        for i in 0..<max(on.count, off.count) {
            let a = i < on.count ? on[i] : nil, b = i < off.count ? off[i] : nil
            if let a = a as? [String: Any], let b = b as? [String: Any] {
                for key in Set(a.keys).union(b.keys).sorted() where text(a[key]) != text(b[key]) {
                    out.append("#\(i) \(className(on, a)).\(key): \(text(a[key])) / \(text(b[key]))")
                }
            } else if text(a) != text(b) {
                out.append("#\(i): \(text(a)) / \(text(b))")
            }
        }
        return out.joined(separator: "; ")
    }()

    /**
     * Whether an edited saved request decodes as a request with the rule asked for. Decoded so a failure
     * returns rather than raises, where iOS raising on the same data ends the app.
     */
    private nonisolated static func decodes(_ data: Data, cellular: Bool) -> Bool {
        guard let reader = try? NSKeyedUnarchiver(forReadingFrom: data) else { return false }
        reader.requiresSecureCoding = true
        reader.decodingFailurePolicy = .setErrorAndReturn
        defer { reader.finishDecoding() }
        guard let request = reader.decodeObject(of: [NSURLRequest.self, NSMutableURLRequest.self],
                                                forKey: rootKey(data)) as? NSURLRequest,
              reader.error == nil else { return false }
        return request.allowsCellularAccess == cellular
    }

    /// Cancels a running transfer on purpose, keeping what it fetched to resume from.
    private func stop(_ id: String, keepingResume: Bool) {
        extras.removeValue(forKey: id)?.cancel()
        guard let task = running.removeValue(forKey: id) else { return }
        stopping.insert(id)
        rewrittenResume.remove(id)
        speeds[id] = nil
        if keepingResume {
            let file = resumeFile(id)
            awaitingResume.insert(id)
            task.cancel(byProducingResumeData: { data in
                Task { @MainActor in
                    // Not for a download removed meanwhile, which would leave the file behind.
                    guard self.awaitingResume.remove(id) != nil, self.index(id) != nil else { return }
                    AppLog.info("downloads", "download \(id) stopped: "
                        + (data.map { "resume data \($0.count) bytes, from \(Self.resumeOffset($0).map { "\($0)" } ?? "?") bytes in" }
                            ?? "no resume data, it will start over"))
                    try? data?.write(to: file, options: .atomic)
                    self.changed()
                }
            })
        } else {
            task.cancel()
        }
    }

    private func reattach(_ found: [(String, Int, URLSessionDownloadTask)]) {
        for (id, _, task) in found {
            if let i = index(id), saved.jobs[i].state == .queued, running[id] == nil {
                saved.jobs[i].state = .downloading
                running[id] = task
                writeTexts(saved.jobs[i].spec)
            } else {
                task.cancel()
            }
        }
        // iOS reports transfers it cancelled while the app was gone (a force quit, a reinstall) just after
        // the session is made, with their resume data. Starting nothing until then keeps a download from
        // starting over from nothing before its resume data arrives.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.launchGrace)
            self.restored = true
            self.changed()
        }
    }

    /// How long after launch the queue waits for iOS's news of cancelled transfers before starting any.
    private static let launchGrace: UInt64 = 2_000_000_000

    private func videoArrived(_ id: String, position: Int, staged: URL) {
        guard let i = index(id), saved.jobs[i].state == .downloading,
              let file = videos(id).dropFirst(position).first,
              let target = try? DownloadPlaces.place(folder, file.path) else {
            try? FileManager.default.removeItem(at: staged)
            return
        }
        do {
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
            try FileManager.default.moveItem(at: staged, to: target)
            let size = (try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            saved.jobs[i].finished += size
        } catch {
            try? FileManager.default.removeItem(at: staged)
            fail(id, error.localizedDescription)
            return
        }
        running[id] = nil
        startVideo(id, index: position + 1)
    }

    private func finishJob(_ id: String) {
        running[id] = nil
        let pending = extras.removeValue(forKey: id)
        Task { @MainActor in
            await pending?.value
            guard let i = self.index(id), self.saved.jobs[i].state == .downloading else { return }
            self.saved.jobs[i].state = .done
            self.saved.jobs[i].bytes = max(self.saved.jobs[i].bytes, self.saved.jobs[i].finished)
            self.saved.jobs[i].total = self.saved.jobs[i].bytes
            self.saved.cellular.removeAll { $0 == id }
            self.speeds[id] = nil
            AppLog.info("downloads", "download \(id) done")
            DownloadStatus.shared.didFinish(self.saved.jobs[i].spec.title)
            // As a download finishing does in the system's apps; nothing plays with the app away.
            Haptics.shared.play("success")
            self.changed()
        }
    }

    private func fail(_ id: String, _ message: String) {
        running[id] = nil
        extras.removeValue(forKey: id)?.cancel()
        speeds[id] = nil
        guard let i = index(id) else { return changed() }
        AppLog.warn("downloads", "download failed id=\(id): \(message)")
        saved.jobs[i].state = .failed
        saved.jobs[i].error = message
        DownloadStatus.shared.didFail(saved.jobs[i].spec.title)
        changed()
    }

    private func progress(_ id: String, written: Int64, expected: Int64) {
        guard let i = index(id), saved.jobs[i].state == .downloading else { return }
        systemCancels[id] = nil
        rewrittenResume.remove(id)
        saved.jobs[i].bytes = saved.jobs[i].finished + written
        if expected > 0 { saved.jobs[i].total = saved.jobs[i].finished + expected }
    }

    // MARK: - Reports

    private func stateMessage() -> [String: Any] {
        let jobs: [[String: Any]] = saved.jobs.map { job in
            var entry: [String: Any] = [
                "id": job.spec.id,
                "state": job.state.rawValue,
                "bytes": job.bytes,
                "total": job.total.map { $0 as Any } ?? NSNull(),
                "error": JSON.orNull(job.error),
            ]
            // Held by Only on Wi-Fi while the phone is on mobile data: the page says "Waiting for Wi-Fi"
            // rather than "Waiting", or a transfer's bare progress with no speed.
            if job.state == .queued || job.state == .downloading, metered, !mayRun(job.spec.id) {
                entry["waitingFor"] = "wifi"
            }
            if job.state == .done {
                let placed = job.spec.files.compactMap { file -> (String, URL)? in
                    guard file.kind != "image", let url = try? DownloadPlaces.place(folder, file.path) else { return nil }
                    return (file.kind, url)
                }
                entry["video"] = JSON.orNull(placed.first { $0.0 == "video" }?.1.path)
                entry["subtitles"] = placed.filter { $0.0 == "subtitle" }.map { $0.1.path }
            }
            return entry
        }
        // The page writes "Saved to" before it: "Saved to this iPhone".
        return ["type": "download-state", "folder": "this \(UIDevice.current.model)", "jobs": jobs]
    }

    private func updateTimer() {
        let busy = saved.jobs.contains { $0.state == .downloading }
        if busy, timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.reportProgress() }
            }
        } else if !busy {
            timer?.invalidate()
            timer = nil
        }
        if !busy {
            // Done only for downloads that finished: a pause or a cancel isn't, though nothing is left to run.
            let done = Set(saved.jobs.filter { $0.state == .done }.map(\.spec.id))
            let paused = saved.jobs.filter { $0.state == .paused }
            // Held by Only on Wi-Fi on mobile data, as the page's "Waiting for Wi-Fi".
            let waiting = saved.jobs.filter { $0.state == .queued && metered && !mayRun($0.spec.id) }
            let held = paused + waiting
            if held.isEmpty {
                DownloadStatus.shared.downloadsStopped(done: done)
            } else {
                // The card stays a while and says Paused or Waiting for Wi-Fi, as the downloads page does.
                DownloadStatus.shared.downloadsHeld(
                    ids: held.map(\.spec.id), titles: held.map(\.spec.title),
                    bytes: held.reduce(0) { $0 + $1.bytes },
                    total: held.reduce(0) { $0 + ($1.total ?? $1.bytes) }, done: done,
                    waitingForWiFi: paused.isEmpty)
            }
        }
    }

    private func reportProgress() {
        let now = ProcessInfo.processInfo.systemUptime
        for job in saved.jobs where job.state == .downloading {
            let id = job.spec.id
            var speed = speeds[id] ?? (since: now, from: job.bytes, value: 0)
            // Measured over a few seconds, so the number holds still enough to read.
            if now - speed.since >= 2 {
                speed.value = max(0, Int64(Double(job.bytes - speed.from) / (now - speed.since)))
                speed.since = now
                speed.from = job.bytes
            }
            speeds[id] = speed
            send?(["type": "download-progress", "id": id, "bytes": job.bytes,
                   "total": job.total.map { $0 as Any } ?? NSNull(), "speed": speed.value])
        }
        // iOS's progress card: everything downloading or waiting to, and what finished under this card,
        // as one bar. Leaving out the finished ones set the bar back at each finish; iOS ended such a card
        // as failed mid-download, most likely for that.
        let covered = DownloadStatus.shared.covering
        let counted = saved.jobs.filter {
            $0.state == .downloading || $0.state == .queued || ($0.state == .done && covered.contains($0.spec.id))
        }
        let downloading = counted.filter { $0.state == .downloading }
        DownloadStatus.shared.update(
            ids: downloading.map(\.spec.id),
            titles: downloading.map(\.spec.title),
            bytes: counted.reduce(0) { $0 + ($1.state == .done ? ($1.total ?? $1.bytes) : $1.bytes) },
            total: counted.reduce(0) { $0 + ($1.total ?? $1.bytes) })
    }

    // MARK: - Files

    private func resumeFile(_ id: String) -> URL { incoming.appendingPathComponent("\(id).resume") }

    private func save() {
        guard let data = try? JSONEncoder().encode(saved) else { return }
        try? data.write(to: stateFile, options: .atomic)
    }

    /// Leaves files another download still uses, such as a show's poster.
    private func deleteFiles(of job: Job) {
        let others = Set(saved.jobs.flatMap { paths(of: $0) }.map(\.path))
        for file in paths(of: job) where !others.contains(file.path) {
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: DownloadPlaces.part(of: file))
            // Empty folders up to the downloads folder go too.
            var dir = file.deletingLastPathComponent()
            while dir.path.hasPrefix(folder.path + "/"),
                  (try? FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty) == true {
                try? FileManager.default.removeItem(at: dir)
                dir = dir.deletingLastPathComponent()
            }
        }
    }

    private func paths(of job: Job) -> [URL] {
        (job.spec.files.map(\.path) + (job.spec.texts ?? []).map(\.path))
            .compactMap { try? DownloadPlaces.place(folder, $0) }
    }

    nonisolated static func parse(_ description: String?) -> (String, Int)? {
        guard let parts = description?.split(separator: "#"), parts.count == 2,
              let position = Int(parts[1]) else { return nil }
        return (String(parts[0]), position)
    }
}

extension DownloadQueue: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        guard let (id, _) = Self.parse(downloadTask.taskDescription) else { return }
        Task { @MainActor in self.progress(id, written: totalBytesWritten, expected: totalBytesExpectedToWrite) }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        guard let (id, position) = Self.parse(downloadTask.taskDescription) else { return }
        // The file goes when this returns, so it moves out of the way here, before the hop to the queue.
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            failures.set(downloadTask.taskIdentifier, "HTTP \(http.statusCode)")
            return
        }
        let staged = incoming.appendingPathComponent("\(id)-\(position).download")
        try? FileManager.default.removeItem(at: staged)
        do {
            try FileManager.default.moveItem(at: location, to: staged)
        } catch {
            failures.set(downloadTask.taskIdentifier, error.localizedDescription)
            return
        }
        Task { @MainActor in self.videoArrived(id, position: position, staged: staged) }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let (id, _) = Self.parse(task.taskDescription) else { return }
        // Taken now, on the delegate's queue, which already ran didFinishDownloadingTo for this task.
        let failure = failures.take(task.taskIdentifier)
        let resume = (error as NSError?)?.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        let message = error?.localizedDescription
        let reason = (error as NSError?)?.userInfo[NSURLErrorBackgroundTaskCancelledReasonKey] as? Int
        let code = (error as NSError?).map { $0.domain == NSURLErrorDomain ? $0.code : 0 }
        let finished = task.taskIdentifier
        Task { @MainActor in
            if self.stopping.remove(id) != nil { return }
            // News of an older transfer, as one iOS cancelled before a relaunch: a newer one runs already.
            if let current = self.running[id], current.taskIdentifier != finished { return }
            if let resume { try? resume.write(to: self.resumeFile(id), options: .atomic) }
            // iOS refused resume data whose rule the app changed (as -3003 did on iOS 27.3): it starts over.
            if self.rewrittenResume.remove(id) != nil, message != nil, code != NSURLErrorCancelled {
                AppLog.warn("downloads", "download \(id): iOS refused the changed resume data (\(message ?? "?")); starting over")
                try? FileManager.default.removeItem(at: self.resumeFile(id))
                self.running[id] = nil
                if let i = self.index(id) { self.saved.jobs[i].state = .queued }
                self.changed()
                return
            }
            // iOS cancelled it, not the app (its own cancels are in `stopping`) and not for anything wrong
            // with the download: a force quit, background refresh turned off, iOS short of resources, or a
            // reinstall, as an AltStore refresh, which may give no reason. Back in the queue, to resume from
            // its resume data, rather than failed ("cancelled") and waiting for Retry.
            if reason != nil || code == NSURLErrorCancelled {
                let count = (self.systemCancels[id] ?? 0) + 1
                self.systemCancels[id] = count
                if count >= Self.systemCancelLimit {
                    self.systemCancels[id] = nil
                    return self.fail(id, "iOS cancelled this download \(count) times in a row with no progress"
                        + (reason.map { " (reason \($0))" } ?? ""))
                }
                self.running[id] = nil
                self.speeds[id] = nil
                if let i = self.index(id), [.downloading, .queued].contains(self.saved.jobs[i].state) {
                    self.saved.jobs[i].state = .queued
                    AppLog.info("downloads", "download \(id): iOS cancelled it (reason \(reason.map { "\($0)" } ?? "none")), back in the queue"
                        + (resume == nil ? " with no resume data" : ""))
                }
                self.changed()
                return
            }
            if let failure {
                self.fail(id, failure)
            } else if let message {
                self.fail(id, message)
            }
        }
    }

    /// Where iOS picked a resumed transfer up, for the log: 0 means it threw the resume data's progress away.
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                                didResumeAtOffset fileOffset: Int64, expectedTotalBytes: Int64) {
        guard let (id, _) = Self.parse(downloadTask.taskDescription) else { return }
        AppLog.info("downloads", "download \(id): iOS resumed at \(fileOffset) of \(expectedTotalBytes) bytes")
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in
            self.backgroundCompletion?()
            self.backgroundCompletion = nil
        }
    }
}

/// Failures by task, shared between the delegate's queue and the queue's actor.
final class Failures: @unchecked Sendable {
    private let lock = NSLock()
    private var byTask: [Int: String] = [:]

    func set(_ task: Int, _ message: String) {
        lock.lock(); defer { lock.unlock() }
        byTask[task] = message
    }

    func take(_ task: Int) -> String? {
        lock.lock(); defer { lock.unlock() }
        return byTask.removeValue(forKey: task)
    }
}
