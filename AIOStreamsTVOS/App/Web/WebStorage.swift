import Foundation

/**
 * The app's copy of the page's localStorage, by origin, in the user defaults.
 * tvOS may drop a web view's data between launches, and the bridge script
 * puts back what is missing as the page starts. tvOS warns at 512 KB of an
 * app's user defaults and ends the app at 1 MB, so the copy is kept to a
 * budget in the bytes the defaults store, under that warning. As the working
 * aiostreams-tvos project keeps it.
 */
final class WebStorage {
    private static let key = "aiostreams.webStorageByOrigin"
    /// The UIWebView build's copy, which nothing reads any more.
    private static let oldKeys = ["aiostreams.webStorage", "aiostreams.clearWebStorage"]
    /// The copy's budget, in the bytes the user defaults store (`bytes`): under tvOS's 512 KB warning,
    /// with room left for the app's own few defaults beside it. Counted in characters before, a copy
    /// holding text past ASCII (a theme with one curly quote, a title in another script) took twice
    /// that or more, and could reach toward the 1 MB at which tvOS ends the app.
    private static let maxBytes = 450_000
    /// Any one value but a CSS item's copy, in the same bytes: past it, a value isn't kept.
    private static let maxValueBytes = 200_000

    private var items: [String: [String: String]] = [:]
    /// Each entry's bytes (`bytes`), and their sum, kept as entries change: measured afresh on every
    /// write, each scanning the whole copy, a start's catch-up scanned tens of megabytes on the main
    /// thread.
    private var costs: [String: [String: Int]] = [:]
    private var size = 0

    /**
     * The page load whose writes count (`begin`), which the bridge sends with each: nil while the app's
     * data is reset, until the next page loads. The old page runs on through a reset, and its writes
     * meanwhile went back into the cleared copy, to be put back into the new page as it started.
     */
    private var load: String?

    init() {
        for old in Self.oldKeys { UserDefaults.standard.removeObject(forKey: old) }
        let saved = UserDefaults.standard.dictionary(forKey: Self.key) ?? [:]
        for (origin, value) in saved {
            guard let entries = value as? [String: Any] else { continue }
            for (key, text) in entries {
                if let text = text as? String { put(text, at: key, in: origin) }
            }
        }
        // A copy saved by a build that counted characters can be past the budget in bytes: its CSS
        // items' copies, which the page fetches again, go first, the longest first.
        if size > Self.maxBytes, freeCss(toFit: 0) { scheduleSave() }
    }

    /// For the bridge script's `__STORAGE__`.
    var json: String {
        JSON.string(items) ?? "null"
    }

    var keyCount: Int {
        items.values.reduce(0) { $0 + $1.count }
    }

    /**
     * About what the user defaults take for `text`: a property list stores a string as ASCII, a byte
     * each, if it's all ASCII, and as UTF-16, two bytes a unit, if any of it isn't (and an emoji is
     * several units, though one character).
     */
    private static func bytes(_ text: String) -> Int {
        text.utf8.allSatisfy { $0 < 0x80 } ? text.utf8.count : text.utf16.count * 2
    }

    private static func bytes(_ key: String, _ value: String) -> Int {
        bytes(key) + bytes(value)
    }

    /// Keeps `value` under `key`, its cost with it. Every change to `items` goes through here or `take`.
    private func put(_ value: String, at key: String, in origin: String) {
        let cost = Self.bytes(key, value)
        size += cost - (costs[origin]?[key] ?? 0)
        items[origin, default: [:]][key] = value
        costs[origin, default: [:]][key] = cost
    }

    /// Takes `key` out. Whether it was there.
    @discardableResult
    private func take(_ key: String, from origin: String) -> Bool {
        guard items[origin]?.removeValue(forKey: key) != nil else { return false }
        size -= costs[origin]?.removeValue(forKey: key) ?? 0
        return true
    }

    /// Takes everything of `origin` out.
    private func takeAll(_ origin: String) {
        size -= costs[origin]?.values.reduce(0, +) ?? 0
        items[origin] = [:]
        costs[origin] = [:]
    }

    /// A new page load, whose writes count from now on; the bridge script sends its id with each.
    func begin() -> String {
        let id = UUID().uuidString
        load = id
        return id
    }

    /// The page's copies of custom CSS items (upstream's lib/css-items), each under its text's hash.
    private static let cssPrefix = "aiostreams-web-css:"

    private static func isCss(_ key: String) -> Bool {
        key.hasPrefix(cssPrefix)
    }

    /**
     * Takes CSS items' copies out, the longest first, until `needed` more bytes fit in the budget.
     * Only if taking them all out would make that room: else none goes, as they'd be lost for nothing
     * (the page fetches them again, but only from the community site or the theme's address). Whether
     * any went.
     */
    @discardableResult
    private func freeCss(toFit needed: Int) -> Bool {
        var room = Self.maxBytes - size
        guard room < needed else { return false }
        var copies: [(origin: String, key: String, bytes: Int)] = []
        for (origin, entries) in costs {
            for (key, cost) in entries where Self.isCss(key) {
                copies.append((origin: origin, key: key, bytes: cost))
            }
        }
        let freeable = copies.reduce(0) { $0 + $1.bytes }
        // `needed` 0 is a copy past the budget as it stands, which goes down as far as it can.
        guard needed == 0 || room + freeable >= needed else { return false }
        var removed = false
        for copy in copies.sorted(by: { $0.bytes > $1.bytes }) where room < max(needed, 0) || room < 0 {
            take(copy.key, from: copy.origin)
            room += copy.bytes
            removed = true
        }
        return removed
    }

    /**
     * A `tvos-storage` message from the page. A value the copy has no room for leaves the one it had,
     * so a full copy never loses the session or the settings by their being written again. The CSS
     * items' copies, which a few large themes can fill it with, only take the room that's left: the
     * page fetches them again where it can, so any other value pushes them out first. A `snapshot`,
     * all the page holds, which the bridge sends once the page has started, brings the copy up to the
     * page's: what wasn't kept as it was written, or was pushed out, gets its chance again.
     */
    func apply(_ message: Message) {
        guard let origin = message.text("origin"), !origin.isEmpty else { return }
        // Only the page loaded last: none through a reset, and not the page it replaced.
        guard let load, message.text("load") == load else { return }
        if message.flag("clear") == true {
            takeAll(origin)
            scheduleSave()
            return
        }
        if let snapshot = message.object("snapshot") {
            resync(origin, snapshot.compactMapValues { $0 as? String })
            return
        }
        guard let key = message.text("key") else { return }
        guard let value = message.text("value") else {
            if take(key, from: origin) { scheduleSave() }
            return
        }
        if store(value, at: key, in: origin) { scheduleSave() }
    }

    /**
     * Keeps `value` under `key` if there's room, or makes room by pushing CSS copies out for any
     * other value. Whether the copy changed. A CSS item's copy may run past `maxValueBytes` where
     * there's room for it, as it's the first to go when there isn't: a community theme is often
     * longer, and without its copy it waited on the community site at every launch before it showed.
     */
    @discardableResult
    private func store(_ value: String, at key: String, in origin: String) -> Bool {
        let css = Self.isCss(key)
        let needed = Self.bytes(key, value)
        guard needed - Self.bytes(key) <= Self.maxValueBytes || css else {
            // Too long to keep: any other value keeps the one it had.
            return false
        }
        let old = costs[origin]?[key] ?? 0
        var changed = false
        if !css, Self.maxBytes - (size - old) < needed {
            changed = freeCss(toFit: needed - old)
        }
        if Self.maxBytes - (size - old) >= needed {
            put(value, at: key, in: origin)
            return true
        }
        if css, take(key, from: origin) { return true }
        return changed
    }

    /**
     * Brings `origin`'s copy up to what the page holds: values that differ or are missing are kept, the
     * page's other values first, the shortest first (a sign-in, a server, a setting, before the longer
     * lists), then its CSS items' copies, the shortest first, in what room is left. A value with no
     * room keeps what the copy had for it, as a write does. Keys the page lacks stay: its removals come
     * as they happen, and a key missing here may be one the page failed to get back as it started,
     * which taking out of the copy would lose for good.
     */
    private func resync(_ origin: String, _ snapshot: [String: String]) {
        let before = items[origin] ?? [:]
        // Kept as the page has them; what differs is taken out to go back in below, the page's or, with no
        // room for that, what was there.
        for (key, value) in before where snapshot[key] != nil && snapshot[key] != value {
            take(key, from: origin)
        }
        let others = snapshot.filter { !Self.isCss($0.key) && before[$0.key] != $0.value }
        let css = snapshot.filter { Self.isCss($0.key) && before[$0.key] != $0.value }
        for (key, value) in others.sorted(by: { Self.bytes($0.key, $0.value) < Self.bytes($1.key, $1.value) }) {
            if !store(value, at: key, in: origin), let had = before[key] {
                // No room for the page's: the copy keeps what it had, if that fits.
                if Self.maxBytes - size >= Self.bytes(key, had) { put(had, at: key, in: origin) }
            }
        }
        for (key, value) in css.sorted(by: { Self.bytes($0.key, $0.value) < Self.bytes($1.key, $1.value) }) {
            store(value, at: key, in: origin)
        }
        if items[origin] != before { scheduleSave() }
    }

    private var pendingSave: DispatchWorkItem?

    /// Once a burst of changes settles.
    private func scheduleSave() {
        pendingSave?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.save() }
        pendingSave = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    func save() {
        pendingSave?.cancel()
        pendingSave = nil
        UserDefaults.standard.set(items, forKey: Self.key)
    }

    /// The app's data reset: nothing the page writes counts until the next page loads (`begin`).
    func clear() {
        pendingSave?.cancel()
        pendingSave = nil
        load = nil
        items.removeAll()
        costs.removeAll()
        size = 0
        UserDefaults.standard.removeObject(forKey: Self.key)
    }
}
