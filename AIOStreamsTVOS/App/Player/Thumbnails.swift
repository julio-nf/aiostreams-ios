import AetherHost
import CoreGraphics
import Foundation
import ImageIO
import QuartzCore

/**
 * Seek-bar thumbnails, answering the page's `player-thumbnail` asks as
 * AIOStreams' desktop and Android apps do: a keyframe's picture for the
 * position, the newest ask wins, the picture in `showingMs` isn't sent again,
 * and each picture is a JPEG the page loads from `/thumbnail/<file>-<ms>.jpg`.
 *
 * Where the player already holds the position, the engine makes the picture
 * from that (`scrubThumbnail`), asking the source for nothing. Elsewhere
 * AetherEngine's FrameExtractor makes them: a decoder of its own on the file,
 * which seeks to the keyframe at or before a position, tone maps HDR and
 * Dolby Vision to SDR, and backs off while the playing video is short of data.
 * Asks are rounded to the second, so the scrub row's neighbours and repeats
 * come from what was made before. All on the main thread but the decoding.
 *
 * A torrent's or a usenet release's stream, served by the app's engine (`EngineStreams`), gets its
 * pictures only from what the player already holds (`buffered`): an extractor's reads elsewhere in
 * the file would have the engine fetch those pieces or articles ahead of the ones playing, so the page
 * leaves the in-app engine's streams without pictures everywhere else.
 */
@MainActor
final class Thumbnails {
    private let send: (Message) -> Void
    private let engine: AetherEngine
    /// Where in a catch-up programme the address now playing starts, in seconds (`AetherPlayer.catchUpOffsetSeconds`).
    private let catchUpOffset: () -> Double
    /// The player's load generation, to drop a still made by the session a catch-up reopen replaced.
    private let catchUpGeneration: () -> Int
    /// The catch-up's current session has loaded and hasn't failed (`AetherPlayer.catchUpThumbnailsReady`).
    private let catchUpReady: () -> Bool

    private var url: String?
    private var file = 0
    private var extractor: FrameExtractor?
    /**
     * An Xtream catch-up archive (`Timeshift`), which addresses time rather than bytes: it answers a byte
     * range with the programme from its start, so the extractor's seeks all landed there and every picture
     * was the programme's first. Its pictures come from what the player already holds of it
     * (`scrubThumbnail`), which needs no connection of its own: what has played and is buffered since the
     * last seek. Elsewhere it answers only with a picture already kept from an earlier ask; it doesn't open
     * the archive, as a panel allowing one connection may refuse that one or take it from playback.
     */
    private var archive: Timeshift?
    /**
     * A stream the app's engine serves: its pictures come only from what the player holds, played and
     * buffered since the last seek, and from earlier asks kept. Nothing opens it a second time.
     */
    private var buffered = false
    /// The newest ask not yet answered, in rounded milliseconds, and the picture showing then.
    private var wanted: (ms: Int64, showing: Int64?)?
    private var working = false
    /// Positions that gave no picture after every try, not tried again for this file.
    private var failed = Set<Int64>()
    /// Tries that gave no picture, by position.
    private var tries: [Int64: Int] = [:]
    /// Whether this file has given a picture yet, when it first gave none, and if it was found to have none.
    private var madeOne = false
    private var firstMiss: CFTimeInterval?
    private var hasNone = false
    private var retry: DispatchWorkItem?
    private var idle: DispatchWorkItem?

    init(engine: AetherEngine, catchUpOffset: @escaping () -> Double,
         catchUpGeneration: @escaping () -> Int, catchUpReady: @escaping () -> Bool,
         send: @escaping (Message) -> Void) {
        self.engine = engine
        self.catchUpOffset = catchUpOffset
        self.catchUpGeneration = catchUpGeneration
        self.catchUpReady = catchUpReady
        self.send = send
    }

    /// The picture for `positionMs`; without one, only opens the file, so the first ask waits less.
    func want(url: String, headers: [String: String], positionMs: Double?, showingMs: Double?) {
        if url != self.url {
            close()
            guard URL(string: url) != nil else { return }
            self.url = url
            file += 1
            buffered = !engine.isLive && EngineStreams.shared.serves(url)
            archive = engine.isLive || buffered ? nil : Timeshift(url)
        }
        // A live channel's pictures come from what the engine keeps of its rewind window
        // (`liveScrubThumbnail`), and an archive's from what the player holds or kept from earlier asks
        // (`pump`): a second connection could take the provider's only one from the player. Any other file
        // gets its decoder here, as it's asked for and again after the idle timer closed it (`stayOpen`),
        // which leaves `url` and `file` as they are, so the pictures already made are still the ones asked for.
        if extractor == nil, archive == nil, !buffered, !engine.isLive, let address = URL(string: url) {
            extractor = engine.makeFrameExtractor(url: address, httpHeaders: headers)
        }
        stayOpen()
        guard extractor != nil || engine.isLive || archive != nil || buffered else { return }
        guard let positionMs else {
            if let extractor { Task { await extractor.prewarm() } }
            return
        }
        // By the second, as other files; an archive's within its length. Where only its minute's picture
        // can be had, that is the answer (`pump`).
        var ms = Int64(max(0, positionMs) / 1000) * 1000
        if let archive { ms = min(ms, Int64(archive.minutes * 60 - 1) * 1000) }
        let showing = showingMs.map { Int64($0.rounded()) }
        if ThumbnailStore.has(path(ms)) {
            wanted = nil
            if ms != showing { answer(ms) }
            return
        }
        if hasNone { return answer(nil) }
        // Not `src: null`: the page takes that for a file with no pictures at all, and stops asking.
        if failed.contains(ms) { return }
        wanted = (ms, showing)
        pump()
    }

    /// The page closed the player.
    func close() {
        idle?.cancel()
        idle = nil
        retry?.cancel()
        retry = nil
        if let extractor { Task { await extractor.shutdown() } }
        extractor = nil
        archive = nil
        buffered = false
        url = nil
        wanted = nil
        failed = []
        tries = [:]
        madeOne = false
        firstMiss = nil
        hasNone = false
    }

    private func pump() {
        guard !working, let ask = wanted, extractor != nil || engine.isLive || archive != nil || buffered else { return }
        wanted = nil
        working = true
        let file = file
        let extractor = extractor, engine = engine
        let archive = archive
        let buffered = buffered
        // The programme's seconds the address now playing starts at, which the engine's own run from.
        let offset = archive != nil ? catchUpOffset() : 0
        let generation = archive != nil ? catchUpGeneration() : 0
        Task { [weak self] in
            let seconds = Double(ask.ms) / 1000
            var picture: CGImage?
            // The picture is kept and sent under this: the ask's own second, or for an archive's minute, the minute's.
            var keep = ask.ms
            if let extractor {
                // What the player holds of the file first, which asks the source for nothing: the first
                // keyframe of the segment that holds the position. Past that, the extractor's own reading.
                if engine.supportsCacheBackedStills {
                    picture = await engine.scrubThumbnail(atSeconds: seconds, maxWidth: Self.width)
                }
                if picture == nil {
                    picture = await extractor.thumbnail(at: seconds, maxWidth: Self.width)
                }
            } else if let archive {
                // What the player holds since the last seek: the picture at the second, with no connection.
                let within = seconds - offset
                if within >= 0, catchUpReady(), engine.supportsCacheBackedStills {
                    picture = await engine.scrubThumbnail(atSeconds: within, maxWidth: Self.width)
                }
                // Outside what the player holds, only a picture already kept from an earlier ask: opening the
                // archive just for a still is a second connection, which one-connection panels refuse or use to
                // break the programme playing.
                if picture == nil {
                    let minute = min(Int(ask.ms / 60_000), archive.minutes - 1)
                    keep = Int64(minute) * 60_000
                }
            } else if buffered {
                // The engine's stream: only what the player holds, which asks the engine for nothing more.
                if engine.supportsCacheBackedStills {
                    picture = await engine.scrubThumbnail(atSeconds: seconds, maxWidth: Self.width)
                }
            } else {
                picture = await engine.liveScrubThumbnail(atSessionSeconds: seconds, maxWidth: Self.width)
            }
            // Off the main thread, which this task runs on (the class is the main actor's): while scrubbing,
            // each picture's encode held up the remote's presses.
            var jpeg: Data?
            if let picture {
                jpeg = await Task.detached(priority: .userInitiated) { Self.jpeg(picture) }.value
            }
            guard let self else { return }
            self.working = false
            guard file == self.file else { return self.pump() }
            // A reopen while the await ran moved the engine onto another session (possibly at the same minute).
            // Its picture belongs to that session, not the programme position calculated above. Put the ask
            // back: the new session may hold it once its load finishes.
            if archive != nil,
               self.catchUpGeneration() != generation || self.catchUpOffset() != offset {
                if self.wanted == nil { self.wanted = ask }
                return self.pump()
            }
            let kept = ThumbnailStore.has(self.path(keep))
            if jpeg != nil || kept {
                self.madeOne = true
                self.tries[ask.ms] = nil
                if let jpeg {
                    ThumbnailStore.keep(self.path(keep), jpeg)
                    // An archive's fallback asks for the minute's kept picture when its exact second isn't in
                    // the player's cache. Keep the first picture made in that minute under that key too.
                    if archive != nil {
                        let minute = ask.ms / 60_000 * 60_000
                        if !ThumbnailStore.has(self.path(minute)) { ThumbnailStore.keep(self.path(minute), jpeg) }
                    }
                }
                // A newer ask went past this one; it's kept for when the row comes back to it.
                if self.wanted == nil, keep != ask.showing { self.answer(keep) }
            } else {
                self.missed(ask)
            }
            self.pump()
        }
    }

    /**
     * No picture, which is mostly for now: the extractor yields while playback is short of data
     * (after it starts, and after each seek, until the buffer has held for 3 s), and an open can
     * fail on the network. Answered `src: null`, the page took the file to have none and asked for
     * nothing more until the setting was turned off and on. So the newest ask is tried again, and
     * the page is told there are none only once the file has given nothing for a while.
     */
    private func missed(_ ask: (ms: Int64, showing: Int64?)) {
        // A live channel has none outside what it keeps now; that isn't the channel having none.
        if engine.isLive { return }
        // A catch-up is the same, but one retry lets its one-minute read reach a position just ahead of the
        // playhead while the scrub row rests there. It never contributes to `hasNone`.
        // So is the engine's stream, past what the player holds.
        if archive != nil || buffered {
            let count = (tries[ask.ms] ?? 0) + 1
            tries[ask.ms] = count
            guard count == 1, wanted == nil else { return }
            retry?.cancel()
            let item = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.wanted == nil, self.archive != nil || self.buffered, !self.hasNone
                    else { return }
                    self.wanted = ask
                    self.pump()
                }
            }
            retry = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: item)
            return
        }
        let now = CACurrentMediaTime()
        if firstMiss == nil { firstMiss = now }
        let count = (tries[ask.ms] ?? 0) + 1
        tries[ask.ms] = count
        NSLog("[thumbnails] none at %lld ms (try %d)", ask.ms, count)
        if !madeOne, count >= Self.triesBeforeNone, now - (firstMiss ?? now) >= Self.secondsBeforeNone {
            NSLog("[thumbnails] the file gave none for %.0f s; telling the page it has none", now - (firstMiss ?? now))
            hasNone = true
            wanted = nil
            return answer(nil)
        }
        if count >= Self.triesPerPosition, madeOne {
            failed.insert(ask.ms)
            return
        }
        // Only the newest ask is tried again; a newer one already waiting goes first.
        guard wanted == nil else { return }
        retry?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.wanted == nil, self.extractor != nil || self.archive != nil, !self.hasNone
                else { return }
                self.wanted = ask
                self.pump()
            }
        }
        retry = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.retrySeconds, execute: item)
    }

    /// Sends the picture, or with nil, that there's none.
    private func answer(_ ms: Int64?) {
        guard let url else { return }
        var message: Message = ["type": "player-thumbnail", "url": url, "src": NSNull()]
        if let ms {
            message["positionMs"] = Double(ms)
            message["src"] = path(ms)
        }
        send(message)
    }

    private func path(_ ms: Int64) -> String {
        Self.path(file: file, ms: ms)
    }

    private static func path(file: Int, ms: Int64) -> String {
        "\(ThumbnailStore.prefix)\(file)-\(ms).jpg"
    }

    /// A decoder holds a connection, so it closes when the page stops asking.
    private func stayOpen() {
        idle?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.working, let extractor = self.extractor else { return }
                self.extractor = nil
                Task { await extractor.shutdown() }
                // The next ask opens it again (`want`), for the same file: its pictures are kept.
            }
        }
        idle = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.idleTimeout, execute: item)
    }

    /// The picture's width; the page shows it about 224 points wide.
    private static let width = 384
    private static let idleTimeout: TimeInterval = 45
    nonisolated private static let quality = 0.75
    /// A position given no picture is tried again this long after.
    private static let retrySeconds: TimeInterval = 1
    /// Once the file has given a picture, a position is given up after this many tries.
    private static let triesPerPosition = 5
    /// Until it has, the page is told the file has none after this many tries at one position,
    /// this long after the first gave none: longer than the extractor yields after a seek.
    private static let triesBeforeNone = 8
    private static let secondsBeforeNone: TimeInterval = 10

    nonisolated private static func jpeg(_ image: CGImage) -> Data? {
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out as CFMutableData, "public.jpeg" as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }
}

/// The JPEGs the page was sent paths for, the newest 256, as the desktop and Android apps keep.
enum ThumbnailStore {
    static let prefix = "/thumbnail/"
    private static let kept = 256
    private static let lock = NSLock()
    private static var images: [String: Data] = [:]
    private static var order: [String] = []

    static func keep(_ path: String, _ jpeg: Data) {
        lock.lock()
        defer { lock.unlock() }
        if images.updateValue(jpeg, forKey: path) == nil { order.append(path) }
        while order.count > kept { images.removeValue(forKey: order.removeFirst()) }
    }

    /// For the web view's scheme handler.
    static func image(_ path: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return images[path]
    }

    static func has(_ path: String) -> Bool {
        image(path) != nil
    }
}
