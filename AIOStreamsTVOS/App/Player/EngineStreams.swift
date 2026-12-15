import AIOEngine
import Foundation

/**
 * The torrent and usenet engine (Engine/, `EngineHost`) as the page uses it: its stream messages go in
 * with `send` (MainViewController's `receive`), and the host's answers go to `toPage`. The bridge offers
 * the page torrents and usenet (`BridgeScript`), so it asks the server for those versions and plays them
 * from the loopback address the host gives.
 *
 * tvOS takes a suspended app's sockets away, and the host's loopback listener with them, whose accept
 * loop then fails for good: the player's address stops answering. So the host stops as the app leaves
 * the screen (`leftScreen`), unless the picture-in-picture window keeps the app playing, and the next
 * message starts one again on a new address. Back on the screen, the page is told
 * (`tvos-engine-restarted`, patches/web/0110), and opens again what it was playing, where it was; the
 * player doesn't reload the old address itself (`isGone`, `AetherPlayer.becameActive`).
 */
@MainActor
final class EngineStreams {
    static let shared = EngineStreams()

    /// Where the host's messages go, as JSON.
    var toPage: ((String) -> Void)?

    /// `EngineHost.start` has been called; the host itself starts with the first message that needs it.
    private var isSetUp = false
    /// Where the running host serves streams (`http://127.0.0.1:<port>`), from its latest stream-ready.
    private var servedFrom: String?
    /// Where the host stopped while the app was away served them; nothing answers there now.
    private var stoppedFrom: String?
    /// A host stopped as the app left the screen, which the page hasn't been told of yet.
    private var stoppedWhileAway = false
    /// Stopped and not back on the screen: a message that would start a host isn't sent, as it would
    /// die with the app's suspension.
    private var away = false

    /**
     * Sends go to the host in order on a queue of their own: one can start a host, which waits up to
     * 5 s for the last to let go of its folders (a teardown tvOS may have frozen mid-way), and the main
     * thread doesn't wait with it. Stopping takes its turn on the same queue (`leftScreen`), also without
     * the main thread waiting, so nothing sent before it starts a host after it.
     */
    private let queue = DispatchQueue(label: "io.github.aiostreams.tvos.engine")

    /// A page message for the host, which starts with the first that needs it (Engine/src/lib.rs).
    func send(_ json: String, type: String) {
        guard setUp() else { return }
        // Neither starts a host: settings are kept for the next, and a close with none running is done.
        if away, type != "engine-settings", type != "stream-close" {
            EngineLogBook.noteStreams("\(type) not sent while the app is away")
            return
        }
        // The type alone: a stream-open carries the usenet servers' passwords and the NZB's address.
        EngineLogBook.noteStreams("page sent \(type)")
        if type == "engine-settings" {
            let folder = Self.folder
            queue.async { EngineHost.send(Self.withRoomFor(json, in: folder)) }
        } else {
            queue.async { EngineHost.send(json) }
        }
    }

    /**
     * The page's Keep on disk (patches/web/0157), capped at a quarter of what this Apple TV has free, what
     * the cache already holds counted as free, as the engine keeps to the size it's given whatever the
     * space. The player buffers within a quarter of the free space too, so the two leave half of it.
     * Asked again each time the page sends its settings, as each page load does; a smaller size than the
     * cache holds trims it, oldest first, as the next host starts.
     */
    nonisolated private static func withRoomFor(_ json: String, in folder: URL) -> String {
        guard let data = json.data(using: .utf8),
              var message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let asked = (message["cache"] as? NSNumber)?.int64Value, asked > 0
        else { return json }
        let held = cacheFolders(in: folder).reduce(Int64(0)) { $0 + bytes(in: $1) }
        let free = (try? FileManager.default.attributesOfFileSystem(forPath: folder.path)[.systemFreeSize]
            as? NSNumber)?.int64Value ?? 0
        let room = (free + held) / 4
        let kept = min(asked, room)
        EngineLogBook.noteStreams(
            "disk cache: \(asked >> 20) MiB asked, \(kept >> 20) MiB kept (\(held >> 20) MiB held, \(free >> 20) MiB free)"
        )
        guard kept != asked else { return json }
        message["cache"] = kept
        guard let capped = try? JSONSerialization.data(withJSONObject: message),
              let text = String(data: capped, encoding: .utf8)
        else { return json }
        return text
    }

    /// The host's state folder, in Caches.
    nonisolated private static var folder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("engine", isDirectory: true)
    }

    /// The engine's disk caches in its folder: torrents' pieces and usenet's articles (Engine/vendor's host).
    nonisolated private static func cacheFolders(in folder: URL) -> [URL] {
        [folder.appendingPathComponent("cache", isDirectory: true),
         folder.appendingPathComponent("usenet-cache", isDirectory: true)]
    }

    nonisolated private static func bytes(in folder: URL) -> Int64 {
        guard let walk = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in walk {
            let values = try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true { total += Int64(values?.totalFileAllocatedSize ?? 0) }
        }
        return total
    }

    /**
     * The app's data reset: the host stops and what it kept on disk goes, after whatever was sent before,
     * so the page that loads next starts with an empty cache. Its state, NZBs and torrents' details, stays.
     */
    func reset() {
        guard isSetUp else {
            DispatchQueue.global(qos: .userInitiated).async {
                for dir in Self.cacheFolders(in: Self.folder) { try? FileManager.default.removeItem(at: dir) }
            }
            return
        }
        let folder = Self.folder
        queue.async {
            _ = EngineHost.stop()
            for dir in Self.cacheFolders(in: folder) { try? FileManager.default.removeItem(at: dir) }
        }
        stoppedFrom = servedFrom ?? stoppedFrom
        servedFrom = nil
    }

    /// The host keeps its state, NZBs and disk cache in Caches, which tvOS may empty when short of space.
    private func setUp() -> Bool {
        if isSetUp { return true }
        let folder = Self.folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        EngineHost.log { line in EngineLogBook.noteStreams(line) }
        // Which size this Apple TV got and the memory it was picked by, for the report.
        let memory = ProcessInfo.processInfo.physicalMemory
        EngineLogBook.noteStreams("engine profile \(Self.profile.rawValue) (\(memory >> 20) MiB of memory)")
        do {
            // The main queue keeps the host's order, a stream-ready before its stream-stats; a Task each needn't.
            try EngineHost.start(directory: folder, profile: Self.profile) { json in
                DispatchQueue.main.async { MainActor.assumeIsolated { EngineStreams.shared.received(json) } }
            }
        } catch {
            EngineLogBook.noteStreams("not started: \(error)")
            return false
        }
        isSetUp = true
        return true
    }

    private func received(_ json: String) {
        // Stats come every second or so and would push out the rest; a failure's reason is in its own message.
        if !json.contains("\"stream-stats\"") { EngineLogBook.noteStreams("to the page: \(json)") }
        if json.contains("\"stream-ready\""), let origin = Self.origin(ofReady: json) {
            if away {
                // From the host the queue is stopping: while away, no other can start.
                stoppedFrom = origin
            } else {
                // A host serving again: whatever was gone before is behind it.
                servedFrom = origin
                stoppedFrom = nil
            }
        }
        toPage?(json)
    }

    /// The app left the screen. The picture-in-picture window keeps it running and playing, so the
    /// host goes on there.
    func leftScreen(playingInWindow: Bool) {
        guard isSetUp, !playingInWindow else { return }
        away = true
        // After whatever was sent before, without the main thread waiting on it: a send ahead may be a
        // host starting, waiting out the last one's teardown. Taken as stopped at once, whether a host
        // ran or not: with none, the page has no engine stream, and the restart it's told of does nothing.
        queue.async {
            if EngineHost.stop() { EngineLogBook.noteStreams("stopped as the app left the screen") }
        }
        stoppedWhileAway = true
        stoppedFrom = servedFrom ?? stoppedFrom
        servedFrom = nil
    }

    /// Back on the screen: whether a host was stopped while the app was away, once.
    func takeStoppedWhileAway() -> Bool {
        away = false
        defer { stoppedWhileAway = false }
        return stoppedWhileAway
    }

    /// Whether `url` is served by the running host: a torrent's or a usenet release's stream.
    func serves(_ url: String) -> Bool {
        guard let servedFrom else { return false }
        return url.hasPrefix(servedFrom + "/")
    }

    /// Whether `url` was served by a host since stopped, so nothing answers at it.
    func isGone(_ url: String) -> Bool {
        guard let stoppedFrom else { return false }
        return url.hasPrefix(stoppedFrom + "/")
    }

    /**
     * The engine's size for this Apple TV, by its memory. Not the TV profile, which is sized for Android
     * TV's sticks: its 48 MB of piece memory let the engine fetch only about 29 MB ahead of the player,
     * 3 s of a remux and a piece or two at once, with 20 peers once steady, so a torrent fell behind its
     * bitrate and buffered. With 4 GB (the Apple TV 4K from 2022), the engine's largest: 512 MB of
     * pieces, about 30 s of a remux ahead, with 120 then 50 peers. With less (the earlier 4K's 3 GB, the
     * Apple TV HD's 2 GB), the desktop app's: 128 MB, with 100 then 40 peers. Usenet's article memory is
     * 256 MB with either. The disk cache and upload stay as the page sends them, which replace the
     * profile's own as each host starts (`engine-settings`, Engine/src/lib.rs): on this Apple TV, its Keep
     * on disk within the free space (`withRoomFor`).
     */
    private static var profile: EngineHost.Profile {
        ProcessInfo.processInfo.physicalMemory >= largestFrom ? .server : .desktop
    }

    /// Past the 3 GB models, below what a 4 GB one reports.
    private static let largestFrom: UInt64 = 3_500 << 20

    /// `http://127.0.0.1:<port>` of a stream-ready message's address.
    private static func origin(ofReady json: String) -> String? {
        guard let data = json.data(using: .utf8),
              let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              message["type"] as? String == "stream-ready",
              let url = (message["url"] as? String).flatMap(URLComponents.init(string:)),
              let scheme = url.scheme, let host = url.host, let port = url.port
        else { return nil }
        return "\(scheme)://\(host):\(port)"
    }
}
