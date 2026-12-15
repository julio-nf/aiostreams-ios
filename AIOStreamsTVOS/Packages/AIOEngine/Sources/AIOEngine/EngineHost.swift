import AIOEngineFFI
import Foundation

/// AIOStreams' torrent and usenet engine, run inside the app as the Android and desktop apps run it:
/// the page's `stream-open` and the rest go in with `send`, and the engine's answers come back to the
/// `onMessage` given to `start`, as JSON, with a loopback address for the player once a stream is ready.
public enum EngineHost {
    /// Sizes the engine's memory, peers and upload.
    public enum Profile: String, Sendable {
        /// Android TV's sticks and boxes: 48 MB of pieces, 40 then 20 peers.
        case tv
        /// For a device short of memory.
        case lite
        /// The desktop app's: 128 MB of pieces, 100 then 40 peers, 64 dials at once.
        case desktop
        /// The engine's largest: 512 MB of pieces, 120 then 50 peers, 96 dials at once.
        case server
    }

    public struct Failure: Error, CustomStringConvertible, Sendable {
        public let description: String
    }

    /// The engine's release, such as 1.2.2.
    public static var version: String { String(cString: aio_engine_version()) }

    /// Sends the engine's log lines (Info and above) to `onLine`, on its threads. Once per process.
    @discardableResult
    public static func log(to onLine: @escaping @Sendable (String) -> Void) -> Bool {
        let sink = Unmanaged.passRetained(Sink(onLine)).toOpaque()
        let set = aio_engine_set_logger({ context, text in
            guard let context, let text else { return }
            Unmanaged<Sink>.fromOpaque(context).takeUnretainedValue().call(String(cString: text))
        }, sink)
        if !set { Unmanaged<Sink>.fromOpaque(sink).release() }
        return set
    }

    /// Sets up the engine's host, which keeps its state and disk cache in `directory` and passes each
    /// message for the page to `onMessage`, as JSON, on its own threads. The host starts with the first
    /// message that needs it, and again after a `stop`. Once per process: later calls change nothing,
    /// and their `onMessage` is never called.
    public static func start(
        directory: URL,
        profile: Profile = .tv,
        onMessage: @escaping @Sendable (String) -> Void
    ) throws {
        // Kept for the process: the host may call it from any of its threads until the app ends.
        let sink = Unmanaged.passRetained(Sink(onMessage)).toOpaque()
        let failed = directory.path.withCString { dir in
            profile.rawValue.withCString { name in
                aio_engine_start(dir, name, { context, text in
                    guard let context, let text else { return }
                    Unmanaged<Sink>.fromOpaque(context).takeUnretainedValue().call(String(cString: text))
                }, sink)
            }
        }
        if let failed {
            Unmanaged<Sink>.fromOpaque(sink).release()
            throw Failure(description: take(failed))
        }
    }

    /// Stops the host and both engines, with every stream they serve: tvOS takes a suspended app's
    /// sockets, the host's loopback listener among them. The next `send` or `hold` starts a host again,
    /// on a new address, with the last `engine-settings` sent. Whether a host was running.
    @discardableResult
    public static func stop() -> Bool {
        aio_engine_stop()
    }

    /// A page message as JSON, starting the host where it needs one (`engine-settings` are kept for it,
    /// and a `stream-close` needs none); false when it can't start or the message is none of its.
    @discardableResult
    public static func send(_ json: String) -> Bool {
        json.withCString { aio_engine_send($0) }
    }

    /// A loopback address a torrent's or usenet release's file can be read from, held open until
    /// `release(key:)` whatever the page sends; a torrent's only as verified. `held` is JSON with
    /// `torrent` or `usenet`, and `choose`. Blocks up to `timeout`, so never on the main thread.
    public static func hold(key: String, held: String, timeout: TimeInterval) throws -> String {
        var error: UnsafeMutablePointer<CChar>?
        let ms = UInt64(max(0, timeout) * 1000)
        let url = key.withCString { key in
            held.withCString { held in aio_engine_hold(key, held, ms, &error) }
        }
        if let url { return take(url) }
        throw Failure(description: error.map(take) ?? "the engine held nothing")
    }

    public static func release(key: String) {
        key.withCString { aio_engine_release($0) }
    }

    /// A string the engine handed out, freed.
    private static func take(_ text: UnsafeMutablePointer<CChar>) -> String {
        defer { aio_engine_free(text) }
        return String(cString: text)
    }
}

/// What the engine's C callbacks reach through their context pointer.
private final class Sink: Sendable {
    let call: @Sendable (String) -> Void
    init(_ call: @escaping @Sendable (String) -> Void) { self.call = call }
}
