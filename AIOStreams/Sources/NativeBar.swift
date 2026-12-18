import UIKit

/// The web app's bottom bar drawn as the system's Liquid glass (iOS 26), where Liquid glass is the
/// chosen Glass surface. Safari's engine can't draw glass that bends what's behind it, so the page
/// keeps its own bar where it is, unseen, and reports where it and each tab sit (`nav-bar`); this
/// draws them there. It takes no touches: they go through to the page's bar beneath, so its pages,
/// its You menu and screen readers work as they always have.
final class NativeBar: UIView {
    /// Whether this system draws Liquid glass, which the page is told as `nativeBar`.
    nonisolated static var available: Bool {
        if #available(iOS 26, *) { return true }
        return false
    }

    private struct Item: Equatable {
        var id: String
        var name: String
        var current: Bool
        var picture: String?
        var initial: String?
        var frame: CGRect
    }

    private weak var webView: UIView?
    private let glass: UIVisualEffectView
    private let selection = UIView()
    private var tabs: [String: TabView] = [:]
    private var items: [Item] = []
    private var rest: CGRect = .zero
    private var named = true
    private var shown = false
    private var away = false
    private var covered = false
    /// The player has the screen, or a page is loading.
    var suspended = false {
        didSet { if suspended != oldValue { applyVisibility(animated: true) } }
    }

    init(webView: UIView) {
        self.webView = webView
        if #available(iOS 26, *) {
            glass = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
        } else {
            glass = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
        }
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        glass.layer.cornerCurve = .continuous
        glass.alpha = 0
        addSubview(glass)
        selection.backgroundColor = UIColor.white.withAlphaComponent(0.14)
        selection.layer.cornerCurve = .continuous
        selection.alpha = 0
        glass.contentView.addSubview(selection)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// The page left, or its process ended: nothing is shown until it reports again.
    func reset() {
        shown = false
        applyVisibility(animated: false)
    }

    /// A `nav-bar` message from the page.
    func update(_ message: [String: Any]) {
        shown = message["shown"] as? Bool ?? false
        guard shown, let rect = Self.rect(message["rect"]) else {
            applyVisibility(animated: true)
            return
        }
        away = message["away"] as? Bool ?? false
        covered = message["covered"] as? Bool ?? false
        named = message["named"] as? Bool ?? true
        let next = (message["items"] as? [[String: Any]] ?? []).compactMap { raw -> Item? in
            guard let id = raw["id"] as? String, let frame = Self.rect(raw) else { return nil }
            return Item(
                id: id,
                name: raw["name"] as? String ?? "",
                current: raw["current"] as? Bool ?? false,
                picture: raw["picture"] as? String,
                initial: raw["initial"] as? String,
                frame: frame
            )
        }
        let moved = rect != rest
        let wasVisible = glass.alpha > 0
        rest = rect
        layoutBar(next, animated: wasVisible && !moved)
        applyVisibility(animated: true)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutBar(items, animated: false)
    }

    // MARK: - Drawing

    private func layoutBar(_ next: [Item], animated: Bool) {
        guard let webView, rest.width > 0 else { return }
        let frame = webView.convert(rest, to: self)
        // Where it is now, slid or not, is kept: the slide away and back is animated by
        // applyVisibility, which a jump here would leave nothing to move.
        UIView.performWithoutAnimation {
            let slid = glass.transform
            glass.transform = .identity
            glass.frame = frame
            glass.layer.cornerRadius = min(frame.height, frame.width) / 2
            glass.transform = slid
        }
        for id in Set(tabs.keys).subtracting(next.map(\.id)) {
            tabs.removeValue(forKey: id)?.removeFromSuperview()
        }
        for item in next {
            let tab = tabs[item.id] ?? {
                let made = TabView()
                glass.contentView.addSubview(made)
                tabs[item.id] = made
                return made
            }()
            tab.frame = item.frame
            tab.show(id: item.id, name: item.name, named: named, current: item.current,
                     picture: item.picture, initial: item.initial)
        }
        let current = next.first(where: \.current)
        let move = {
            if let current {
                self.selection.frame = current.frame
                self.selection.layer.cornerRadius = min(current.frame.height, current.frame.width) / 2
                self.selection.alpha = 1
            } else {
                self.selection.alpha = 0
            }
        }
        // The highlight slides to a newly chosen tab, as the system's tab bar's does.
        let slides = animated && current != nil && items.first(where: \.current)?.id != current?.id
            && selection.alpha > 0
        if slides {
            UIView.animate(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.8,
                           initialSpringVelocity: 0, options: [.beginFromCurrentState], animations: move)
        } else {
            UIView.performWithoutAnimation(move)
        }
        items = next
    }

    /// Below the screen while the page has slid its bar away.
    private var awayTransform: CGAffineTransform {
        guard away else { return .identity }
        // From where it rests: its center and bounds, unlike its frame, ignore the slide.
        let top = glass.center.y - glass.bounds.height / 2
        return CGAffineTransform(translationX: 0, y: bounds.maxY - top + 8)
    }

    private func applyVisibility(animated: Bool) {
        let visible = shown && !covered && !suspended
        let fade = { self.glass.alpha = visible ? 1 : 0 }
        let slide = { self.glass.transform = self.awayTransform }
        guard animated else {
            fade()
            slide()
            return
        }
        UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .curveEaseOut], animations: fade)
        // Down below the screen as the page scrolls on, and back as it scrolls up, as the web
        // app's bar slides; with a spring, as the system's own bars move.
        if glass.transform != awayTransform {
            UIView.animate(withDuration: 0.4, delay: 0, usingSpringWithDamping: 0.88, initialSpringVelocity: 0,
                           options: [.beginFromCurrentState, .allowUserInteraction], animations: slide)
        }
    }

    private static func rect(_ value: Any?) -> CGRect? {
        guard let raw = value as? [String: Any],
              let x = (raw["x"] as? NSNumber)?.doubleValue, let y = (raw["y"] as? NSNumber)?.doubleValue,
              let width = (raw["width"] as? NSNumber)?.doubleValue, let height = (raw["height"] as? NSNumber)?.doubleValue
        else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

/// One of the bar's tabs: its icon (or the avatar, for You) over its name.
private final class TabView: UIView {
    private let icon = UIImageView()
    private let avatar = UIImageView()
    private let initialLabel = UILabel()
    private let label = UILabel()
    private var shownPicture: String?
    /// The last initial the page showed: once its picture loads it shows none, and the tab's name ("You")
    /// would give a wrong letter while the app has no picture yet.
    private var lastInitial: String?

    override init(frame: CGRect) {
        super.init(frame: frame)
        icon.contentMode = .center
        avatar.contentMode = .scaleAspectFill
        avatar.clipsToBounds = true
        avatar.backgroundColor = UIColor(red: 0.42, green: 0.36, blue: 0.95, alpha: 0.35)
        initialLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        initialLabel.textColor = .white
        initialLabel.textAlignment = .center
        avatar.addSubview(initialLabel)
        label.font = .systemFont(ofSize: 10.5, weight: .medium)
        label.textAlignment = .center
        label.adjustsFontForContentSizeCategory = false
        for view in [icon, avatar, label] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(id: String, name: String, named: Bool, current: Bool, picture: String?, initial: String?) {
        let colour: UIColor = current ? .white : UIColor(white: 0.78, alpha: 1)
        label.text = name
        label.textColor = colour
        label.isHidden = !named
        let isAccount = id == "account"
        icon.isHidden = isAccount
        avatar.isHidden = !isAccount
        if isAccount {
            if let initial, !initial.isEmpty { lastInitial = initial }
            initialLabel.text = (lastInitial ?? String(name.prefix(1))).uppercased()
            if picture != shownPicture {
                shownPicture = picture
                avatar.image = picture.flatMap(Self.image)
                if avatar.image == nil, let picture { load(picture) }
            }
            initialLabel.isHidden = avatar.image != nil
        } else {
            let config = UIImage.SymbolConfiguration(pointSize: named ? 19 : 22, weight: .medium)
            icon.image = UIImage(systemName: Self.symbol(id, current: current), withConfiguration: config)
            icon.tintColor = colour
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let labelHeight: CGFloat = label.isHidden ? 0 : 13
        let iconSize: CGFloat = avatar.isHidden ? 26 : 24
        let gap: CGFloat = label.isHidden ? 0 : 3
        let top = (bounds.height - iconSize - gap - labelHeight) / 2
        icon.frame = CGRect(x: 0, y: top, width: bounds.width, height: iconSize)
        avatar.frame = CGRect(x: (bounds.width - iconSize) / 2, y: top, width: iconSize, height: iconSize)
        avatar.layer.cornerRadius = iconSize / 2
        initialLabel.frame = avatar.bounds
        label.frame = CGRect(x: 2, y: top + iconSize + gap, width: bounds.width - 4, height: labelHeight)
    }

    /// The web app's icons, as the system's symbols.
    private static func symbol(_ id: String, current: Bool) -> String {
        switch id {
        case "home": current ? "house.fill" : "house"
        case "discover": current ? "safari.fill" : "safari"
        case "search": "magnifyingglass"
        case "favourites": current ? "heart.fill" : "heart"
        case "live": current ? "tv.fill" : "tv"
        case "calendar": "calendar"
        case "activity": "clock.arrow.circlepath"
        case "downloads": current ? "arrow.down.circle.fill" : "arrow.down.circle"
        case "playlists": "music.note.list"
        case "party": current ? "person.2.fill" : "person.2"
        case "settings": current ? "gearshape.fill" : "gearshape"
        default: "circle"
        }
    }

    /// The avatar the page sent, as a `data:` image, or one loaded from its address before.
    private static func image(_ address: String) -> UIImage? {
        if let loaded = loaded[address] { return loaded }
        guard address.hasPrefix("data:"), let comma = address.firstIndex(of: ","),
              let data = Data(base64Encoded: String(address[address.index(after: comma)...]))
        else { return nil }
        return UIImage(data: data)
    }

    /// Avatars loaded from their address, kept for the session.
    private static var loaded: [String: UIImage] = [:]

    /**
     * Loads an avatar the page sent as a web address: one from the server that the page couldn't copy, as
     * with saved artwork off, which the app can read as the page can't. Shown if it's still the one asked for.
     */
    private func load(_ address: String) {
        guard let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        Task { @MainActor [weak self] in
            guard let (data, response) = try? await URLSession.shared.data(from: url),
                  (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
                  let image = UIImage(data: data)
            else {
                AppLog.warn("nav", "avatar didn't load from \(url.host ?? "?")")
                return
            }
            Self.loaded[address] = image
            guard let self, self.shownPicture == address else { return }
            self.avatar.image = image
            self.initialLabel.isHidden = true
        }
    }
}
