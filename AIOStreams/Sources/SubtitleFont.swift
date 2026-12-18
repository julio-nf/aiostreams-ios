import CoreText
import Foundation

/// The page's Font file (Settings > Subtitles > Font file): a .ttf or .otf the person picked, kept
/// in the app's own storage and registered with iOS for this app alone, so subtitles draw in it by
/// its family name (`SubtitleLook.fontFamily`), in the overlay and in Picture in Picture. The page
/// sends it as `subtitle-font`, base64, or without data to drop it, as it does to the Android and
/// desktop apps, and waits for `subtitle-font` back, or `error`.
@MainActor
final class SubtitleFont {
    static let shared = SubtitleFont()

    /// The kept font's family name, while one is kept and registered.
    private(set) var family: String?
    /// The registered file, unregistered before it's replaced or dropped.
    private var registered: URL?

    /// The page's own limit (`font-file.ts`), so nothing larger is written.
    private static let maxBytes = 20 * 1024 * 1024
    private static let prefix = "subtitle-font-"

    private init() {}

    /// Where the font is kept: a folder of the app's own in Application Support, holding one file.
    private var folder: URL? {
        guard let support = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                          appropriateFor: nil, create: true) else { return nil }
        let folder = support.appendingPathComponent("SubtitleFont", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The font kept at an earlier launch, registered again: iOS forgets an app's own fonts as it quits.
    func restore() {
        guard let folder, let file = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .first(where: { $0.lastPathComponent.hasPrefix(Self.prefix) }) else { return }
        if let name = register(file) {
            family = name
            AppLog.info("subtitle-font", "kept font \(name) registered")
        } else {
            AppLog.warn("subtitle-font", "the kept font couldn't be registered; dropped")
            try? FileManager.default.removeItem(at: file)
        }
    }

    /**
     * The page's font, in place of any kept before, or none for `data` nil. Throws a message for the
     * page where it can't be kept, leaving no font kept.
     */
    func keep(name: String?, base64 data: String?) throws {
        drop()
        guard let data else {
            AppLog.info("subtitle-font", "dropped")
            return
        }
        guard let bytes = Data(base64Encoded: data, options: .ignoreUnknownCharacters), !bytes.isEmpty else {
            throw Failure("the font didn't arrive whole")
        }
        guard bytes.count <= Self.maxBytes else { throw Failure("\(name ?? "the font") is too big") }
        guard let folder else { throw Failure("there's no room to keep it") }
        // A new name each time: iOS may hold on to a font file's earlier contents by its address.
        let ext = bytes.starts(with: Data("OTTO".utf8)) ? "otf" : "ttf"
        let file = folder.appendingPathComponent("\(Self.prefix)\(UUID().uuidString).\(ext)")
        do {
            try bytes.write(to: file, options: .atomic)
        } catch {
            throw Failure("it couldn't be saved: \(error.localizedDescription)")
        }
        guard let registeredName = register(file) else {
            try? FileManager.default.removeItem(at: file)
            throw Failure("iOS can't use \(name ?? "this font")")
        }
        family = registeredName
        AppLog.info("subtitle-font", "kept \(name ?? "?") as \(registeredName), \(bytes.count / 1024) KB")
    }

    /// Registers `file` for this app and returns its family name, or nil where iOS can't use it.
    private func register(_ file: URL) -> String? {
        guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(file as CFURL) as? [CTFontDescriptor],
              let first = descriptors.first,
              let name = CTFontDescriptorCopyAttribute(first, kCTFontFamilyNameAttribute) as? String,
              !name.isEmpty else { return nil }
        var error: Unmanaged<CFError>?
        guard CTFontManagerRegisterFontsForURL(file as CFURL, .process, &error) else {
            AppLog.warn("subtitle-font", "registering: \(error?.takeRetainedValue().localizedDescription ?? "?")")
            return nil
        }
        registered = file
        return name
    }

    /// The kept font unregistered and its file deleted, with any other left in the folder.
    private func drop() {
        if let registered { CTFontManagerUnregisterFontsForURL(registered as CFURL, .process, nil) }
        registered = nil
        family = nil
        guard let folder, let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        else { return }
        for file in files where file.lastPathComponent.hasPrefix(Self.prefix) { try? FileManager.default.removeItem(at: file) }
    }

    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}
