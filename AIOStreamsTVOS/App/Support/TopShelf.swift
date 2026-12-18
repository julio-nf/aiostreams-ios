import TVServices

/**
 * The page's `watch-next` list, what Android TV puts in its Watch Next row:
 * the home page's resume points and next episodes, newest first, or none
 * once signed out. Saved where the Top Shelf extension reads it, and tvOS
 * told to ask the extension again.
 */
enum TopShelf {
    /// The last list the page sent was saved, so the same list again needn't be.
    private static var lastSaved = false
    /// The last list the page sent, for the app menu and the diagnostics (`report`).
    private static var received: (date: Date, items: [TopShelfItem], dropped: Int, style: TopShelfStyle, merged: Bool, saved: Bool)?

    static func publish(_ message: Message) {
        let entries = message["items"] as? [Message] ?? []
        let items = entries.compactMap(item)
        // The page's "Merge Continue Watching and Next Up" (patches/web/0074): one row, as the home page shows.
        let merged = message.flag("merged") == true
        // The page's Top Shelf setting (patches/web/0104); a list sent without it, as at sign-out, keeps the last.
        let style = message.text("shelf").flatMap(TopShelfStyle.init(rawValue:)) ?? TopShelfStore.style
        let dropped = entries.count - items.count
        if items == TopShelfStore.load(), merged == TopShelfStore.merged, style == TopShelfStore.style, lastSaved {
            received = (Date(), items, dropped, style, merged, true)
            return
        }
        let saved = TopShelfStore.save(items, merged: merged, style: style)
        lastSaved = saved
        received = (Date(), items, dropped, style, merged, saved)
        let write = TopShelfStore.lastWrite
        var line = "[top-shelf] page sent \(items.count) titles"
        if dropped > 0 { line += " (\(dropped) left out: no ID, title or link)" }
        line += ", \(style.rawValue)"
        if merged { line += ", one row" }
        if message.text("shelf") == nil { line += " (style kept from before)" }
        if saved {
            line += "; saved to \(write.settings) settings and \(write.files) folders, Top Shelf told to ask again"
        } else {
            line += "; not saved: no App Group took it (\(TopShelfStore.entitled.count) groups)"
            if let error = TopShelfStore.lastError { line += ", \(error)" }
        }
        EngineLogBook.note(line)
        if saved {
            TVTopShelfContentProvider.topShelfContentDidChange()
            checkPicture(items, style: style)
        } else {
            NSLog("[top-shelf] no App Group container took the list; groups: %@", TopShelfStore.entitled.joined(separator: ", "))
        }
    }

    /// The first picture asked about, so the same one isn't fetched again with each list.
    private static var checkedPicture: String?
    /// What that fetch answered, for `report`.
    private static var pictureCheck: String?

    /**
     * Fetches the first picture the Top Shelf would draw and logs what came back. tvOS fetches the
     * pictures itself and says nothing of a failure, which shows as a blank tile. This fetch is the
     * app's own, without cookies: a picture that loads here can still be refused to the system (an
     * http address, say), but one that fails here fails there too.
     */
    private static func checkPicture(_ items: [TopShelfItem], style: TopShelfStyle) {
        guard style != .off, let first = items.first else { return }
        let address = (style == .posters ? first.poster : nil) ?? first.image
        guard let address, address != checkedPicture else { return }
        checkedPicture = address
        let host = URLComponents(string: address)?.host ?? "no host"
        guard let url = URL(string: address) else {
            return EngineLogBook.note("[top-shelf] picture check: not an address")
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        let started = Date()
        URLSession(configuration: config).dataTask(with: url) { data, response, error in
            let took = String(format: "%.1f s", Date().timeIntervalSince(started))
            var answer: String
            if let error {
                answer = "failed after \(took): \(error.localizedDescription)"
            } else if let http = response as? HTTPURLResponse {
                answer = "HTTP \(http.statusCode), \(http.mimeType ?? "no type"), \(data?.count ?? 0) bytes in \(took)"
                if !(http.mimeType ?? "").hasPrefix("image/") { answer += " (not a picture)" }
            } else {
                answer = "no answer after \(took)"
            }
            let line = "\(first.label) from \(host): \(answer)"
            DispatchQueue.main.async { pictureCheck = line }
            EngineLogBook.note("[top-shelf] picture check: \(line)")
        }.resume()
    }

    /// The page's language, for the Top Shelf's row titles; tvOS asks the extension again when it changes.
    static func language(_ language: String) {
        guard TopShelfStore.saveLanguage(language) else { return }
        EngineLogBook.note("[top-shelf] row titles now in \(language)")
        TVTopShelfContentProvider.topShelfContentDidChange()
    }

    private static func item(_ entry: Message) -> TopShelfItem? {
        guard let id = entry.text("id"), let title = entry.text("title"), let link = entry.text("link") else { return nil }
        return TopShelfItem(
            id: id,
            episode: entry.text("kind") == "episode",
            title: title,
            episodeTitle: entry.text("episodeTitle"),
            season: entry.number("season").map { Int($0) },
            number: entry.number("episode").map { Int($0) },
            image: entry.text("image").map { TopShelfStore.sized($0) },
            poster: entry.text("poster").map { TopShelfStore.sized($0, width: TopShelfStore.posterWidth) },
            positionMs: entry.number("positionMs") ?? 0,
            durationMs: entry.number("durationMs"),
            link: link
        )
    }

    /**
     * Where the Top Shelf breaks down, for the app menu and the diagnostics: the App Groups the signing
     * kept, the extension in the app and whether its groups meet the app's, the page's list and its
     * pictures, what tvOS last asked the extension and why it showed what it did, and the recent saves.
     */
    static var report: [String] {
        let groups = TopShelfStore.entitled.count
        let containers = TopShelfStore.folders.count
        let appex = Bundle.main.builtInPlugInsURL?.appendingPathComponent("AIOStreamsTopShelf.appex")
        let bundled = appex.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        let ids = bundled ? appex.map { identity(of: $0) } ?? "-" : "-"
        let extensionGroups: String
        if bundled, let appex, let profile = provisionedGroups(in: appex) {
            let shared = Set(profile).intersection(TopShelfStore.entitled).count
            extensionGroups = "its profile has \(profile.count) App Groups, \(shared) shared with the app"
                + (profile.isEmpty ? "" : " (\(profile.map(shortGroup).joined(separator: " ")))")
        } else {
            extensionGroups = bundled ? "no profile in it" : "removed by the signing or install"
        }
        let appProfile = provisionedGroups(in: Bundle.main.bundleURL)
            .map { "\($0.count) App Groups, \(Set($0).intersection(TopShelfStore.entitled).count) of the app's" }
            ?? "none"
        let time = { (date: Date) in DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .medium) }
        var page = "nothing yet since the app started"
        if let received {
            page = "\(received.items.count) titles at \(time(received.date)), \(received.style.rawValue)"
            if received.merged { page += ", one row" }
            if received.dropped > 0 { page += ", \(received.dropped) left out" }
            if !received.saved { page += ", not saved" }
        }
        var asked = "never, or not into a group the app can read"
        if let last = TopShelfStore.lastAsked() {
            asked = "\(DateFormatter.localizedString(from: last.date, dateStyle: .short, timeStyle: .medium)), showed \(last.shown)"
            if !last.why.isEmpty { asked += ": \(last.why)" }
        }
        let saved = TopShelfStore.load()
        var lines = [
            "Top Shelf: app has \(groups) App Groups (\(TopShelfStore.entitled.map(shortGroup).joined(separator: " "))), \(containers) containers",
            "Top Shelf extension: \(bundled ? "in the app" : "missing"); \(extensionGroups)",
            "Top Shelf IDs: \(ids)",
            "Top Shelf asked: \(asked)",
            "Top Shelf list: \(page); saved \(saved.count), style \(TopShelfStore.style.rawValue), language \(TopShelfStore.language)",
            "Top Shelf pictures: \(pictures(saved))",
            "Top Shelf picture check: \(pictureCheck ?? "none since the app started")",
            "App's profile: \(appProfile); last save: \(TopShelfStore.lastWrite.settings) settings, \(TopShelfStore.lastWrite.files) folders"
                + (TopShelfStore.lastError.map { "; folder error \($0)" } ?? ""),
        ]
        let log = EngineLogBook.recentTopShelf
        if !log.isEmpty {
            lines.append("Top Shelf log, newest last:")
            lines += log
        }
        return lines
    }

    /**
     * The saved titles' pictures, by what tvOS fetches: the system loads them itself, not the app, so one
     * it can't reach (another network, a login it doesn't have) shows as a blank tile. Neither the
     * address nor a key in it is shown, only its scheme and whether it carries one.
     */
    private static func pictures(_ items: [TopShelfItem]) -> String {
        guard !items.isEmpty else { return "no titles" }
        func count(_ addresses: [String]) -> String {
            let urls = addresses.compactMap { URLComponents(string: $0) }
            let https = urls.filter { $0.scheme == "https" }.count
            let keyed = urls.filter {
                ($0.queryItems ?? []).contains { ["api_key", "apikey", "token", "x-emby-token"].contains($0.name.lowercased()) }
            }.count
            let hosts = Set(urls.compactMap(\.host)).count
            let http = urls.count - https
            return "\(addresses.count) (\(https) https, \(http) http, \(hosts) hosts, \(keyed) with a key in the address)"
        }
        let images = items.compactMap(\.image)
        let posters = items.compactMap(\.poster)
        let noImage = items.count - images.count
        let noPoster = items.count - posters.count
        return "thumbnails \(count(images)), \(noImage) without; posters \(count(posters)), \(noPoster) without"
    }

    /// The end of a group's name, which is what differs: `group.43bbbe81cd2851c0.1` is `…c0.1`.
    private static func shortGroup(_ group: String) -> String {
        group.count > 6 ? "…" + String(group.suffix(4)) : group
    }

    /**
     * The App Groups in a bundle's `embedded.mobileprovision`, which the
     * signing tool puts there: what tvOS lets that bundle use. The profile is
     * a signed message wrapping a plist, which is read straight out of it.
     */
    private static func provisionedGroups(in bundle: URL) -> [String]? {
        guard let plist = profile(in: bundle) else { return nil }
        let entitlements = plist["Entitlements"] as? [String: Any]
        return entitlements?["com.apple.security.application-groups"] as? [String] ?? []
    }

    /**
     * The app's and the extension's bundle IDs, and the App ID the extension's
     * profile is for. tvOS only runs the extension if its ID starts with the
     * app's and the profile's App ID covers it (exactly, or by a `*`).
     */
    private static func identity(of appex: URL) -> String {
        let app = Bundle.main.bundleIdentifier ?? "?"
        let ext = Bundle(url: appex)?.bundleIdentifier ?? "?"
        guard let plist = profile(in: appex) else { return "app \(app), extension \(ext), no profile" }
        let entitlements = plist["Entitlements"] as? [String: Any]
        let appID = entitlements?["application-identifier"] as? String ?? "?"
        // Without the team prefix, which is what the bundle ID is matched against.
        let pattern = appID.split(separator: ".", maxSplits: 1).last.map(String.init) ?? appID
        let covered = pattern.hasSuffix("*") ? ext.hasPrefix(String(pattern.dropLast())) : ext == pattern
        let platforms = (plist["Platform"] as? [String])?.joined(separator: "/") ?? "?"
        let expires = (plist["ExpirationDate"] as? Date).map {
            ", profile ends \(DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .none))"
        } ?? ""
        return "app \(app), extension \(ext)\(ext.hasPrefix(app + ".") ? "" : " (not under the app's)"); "
            + "its profile is for \(pattern) on \(platforms)\(covered ? "" : ", which doesn't cover it")\(expires)"
    }

    /// A bundle's `embedded.mobileprovision`, as its plist.
    private static func profile(in bundle: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: bundle.appendingPathComponent("embedded.mobileprovision")),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data.subdata(in: start.lowerBound..<end.upperBound), format: nil
              ) as? [String: Any]
        else { return nil }
        return plist
    }
}
