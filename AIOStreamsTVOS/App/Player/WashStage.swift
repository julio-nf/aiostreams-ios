import UIKit

/**
 * "Background from artwork"'s wash, drawn by the app beneath everything (patches/web/0050, the page's
 * `tvos-wash`). The page faded each new wash in over the last on a canvas behind the whole page, and
 * while that ran WebKit made the canvas a layer the screen's size at 2x, and every part of the page
 * over it layers of their own: resting on card after card started fade after fade, which lagged and
 * ended the page's process for memory. Here the fade costs the page nothing.
 *
 * The wash is the one the app already makes for the page (ArtWash, `/wash`, patch 0043), from its
 * cache: a 320x180 picture stretched to cover the screen, as the page's canvas was. Once it's drawn
 * the app says so, and the page clears its background over it.
 */
@MainActor
final class WashStage {
    let view = UIView()
    /// Tells the page a wash is drawn, or couldn't be, so it draws its own.
    var reply: (Message) -> Void = { _ in }
    /// The wash shown, for the keyboard's box to be drawn the same (SearchKeyboard's `KeyboardLook`).
    private(set) var image: UIImage?
    /**
     * The wash as it shows, for the keyboard's box to be drawn the same (`KeyboardLook`): the box's
     * colour custom CSS gives it (`look`'s tint), then the picture, each as faded as here, at a small
     * size, as the picture is a blur. A theme that hides the picture and colours the box from the
     * artwork (`[data-ui=art-wash]{background-color:var(--art-tint)}`) had the keyboard's box in the
     * page's colour instead, black where the page showed the artwork's colour. Nil where none of it shows.
     */
    var keyboardImage: UIImage? {
        guard !view.isHidden, view.alpha > 0, view.bounds.width > 0, view.bounds.height > 0 else { return nil }
        var tint: UIColor?
        if let colour = view.backgroundColor {
            var alpha: CGFloat = 0
            _ = colour.getRed(nil, green: nil, blue: nil, alpha: &alpha)
            if alpha > 0 { tint = colour }
        }
        let shownPicture = picture.alpha > 0 ? image : nil
        guard tint != nil || shownPicture != nil else { return nil }
        let size = CGSize(width: Self.keyboardWidth,
                          height: (Self.keyboardWidth * view.bounds.height / view.bounds.width).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let faded = view.alpha
        let pictureAlpha = picture.alpha
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            let cg = context.cgContext
            cg.setAlpha(faded)
            cg.beginTransparencyLayer(auxiliaryInfo: nil)
            if let tint {
                tint.setFill()
                cg.fill(CGRect(origin: .zero, size: size))
            }
            if let shownPicture, shownPicture.size.width > 0, shownPicture.size.height > 0 {
                // Stretched to cover, as the wash's picture is (`scaleAspectFill`).
                let k = max(size.width / shownPicture.size.width, size.height / shownPicture.size.height)
                let drawn = CGSize(width: shownPicture.size.width * k, height: shownPicture.size.height * k)
                shownPicture.draw(in: CGRect(x: (size.width - drawn.width) / 2, y: (size.height - drawn.height) / 2,
                                             width: drawn.width, height: drawn.height),
                                  blendMode: .normal, alpha: pictureAlpha)
            }
            cg.endTransparencyLayer()
        }
    }
    /// The keyboard's copy's width: the wash is a blur, so a small one stretched looks the same.
    private static let keyboardWidth: CGFloat = 480

    /**
     * Holds the pictures, above the view's own colour: the page's wash is a box (`[data-ui=art-wash]`)
     * with its canvas inside, and custom CSS can fade or hide either, or colour the box beneath the
     * picture (`look`).
     */
    private let picture = UIView()

    private var shown: UIImageView?
    private var owner: Int?
    private var src: String?

    /// As the page's own (art-wash.tsx's `FADE_MS`, ease-out).
    private static let fadeSeconds: TimeInterval = 0.6

    init() {
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.clipsToBounds = true
        view.isHidden = true
        picture.frame = view.bounds
        picture.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        picture.isUserInteractionEnabled = false
        view.addSubview(picture)
    }

    /**
     * The page's `tvos-wash-look` (patches/web/0139): how custom CSS styles the page's own wash, which
     * this one is drawn in place of. `opacity` is the box's (0 where it's hidden), `image` the picture's
     * (0 where its canvas is hidden), and `tint` the box's background colour beneath the picture, which
     * shows where the picture is faded or hidden, as a theme's flat wash does. Without custom CSS the box
     * has no colour and both are 1, so the wash is drawn as before.
     */
    func look(_ message: Message) {
        looks += 1
        lastLook = Date()
        let unit = { (value: Double?) in CGFloat(min(max(value ?? 1, 0), 1)) }
        view.alpha = unit(message.number("opacity"))
        picture.alpha = unit(message.number("image"))
        let tint = message.object("tint")
        let channel = { (name: String) in CGFloat(min(max(tint?.number(name) ?? 0, 0), 255)) / 255 }
        let alpha = CGFloat(min(max(tint?.number("a") ?? 0, 0), 1))
        view.backgroundColor = alpha > 0
            ? UIColor(red: channel("r"), green: channel("g"), blue: channel("b"), alpha: alpha) : .clear
    }

    /// How many `tvos-wash-look` messages came since the page loaded, and when the last did.
    private var looks = 0
    private var lastLook: Date?

    /**
     * For the app menu's report: whether the wash shows, which art it's of, and the look custom CSS
     * gave it, with how many looks the page sent, so a theme the wash doesn't follow can be told apart
     * from a look that never arrived.
     */
    var summary: String {
        let shownText = view.isHidden ? "none" : "shown"
        let art = src.flatMap { URL(string: $0)?.lastPathComponent } ?? "no art"
        var tintText = "no tint"
        if let color = view.backgroundColor {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            if color.getRed(&r, green: &g, blue: &b, alpha: &a), a > 0 {
                tintText = String(format: "tint rgb(%.0f %.0f %.0f / %.2f)", r * 255, g * 255, b * 255, a)
            }
        }
        let ago = lastLook.map { String(format: ", last %.0f s ago", Date().timeIntervalSince($0)) } ?? ""
        return "\(shownText) (\(art)), alpha \(String(format: "%.2f", view.alpha)), "
            + "picture \(String(format: "%.2f", picture.alpha)), \(tintText), "
            + "\(looks) look\(looks == 1 ? "" : "s") from the page\(ago)"
    }

    /// As the page has it with no custom CSS: the picture whole, and no colour beneath it.
    private func plainLook() {
        looks = 0
        lastLook = nil
        view.alpha = 1
        picture.alpha = 1
        view.backgroundColor = .clear
    }

    /// The page's `tvos-wash`: the wash of the art at `src`, or none.
    func handle(_ message: Message) {
        let id = Int(message.number("id") ?? 0)
        guard let src = message.text("src") else {
            if owner == nil || owner == id { clear() }
            return
        }
        owner = id
        guard src != self.src || shown == nil else { return drawn(id, src, true) }
        self.src = src
        guard let address = URL(string: src) else { return drawn(id, src, false) }
        ArtWash.make(address) { made in
            let image = made.flatMap { UIImage(data: $0.png)?.preparingForDisplay() }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.owner == id, self.src == src else { return }
                guard let image else { return self.drawn(id, src, false) }
                // A new title's wash is ready at once, from the cache, and its backdrop a moment later,
                // so the wash around and below the art changed first: a flash there as the art came
                // in. Over another wash it waits for the art, which the page asks for just before.
                if self.shown != nil, self.waitForArt() {
                    self.hold(image)
                } else {
                    self.show(image)
                }
                self.drawn(id, src, true)
            }
        }
    }

    /// The page reloaded, or its process ended.
    func reset() {
        clear()
        plainLook()
    }

    /// The backdrop is loading new art (BackdropStage's `awaitingArt`).
    var waitForArt: () -> Bool = { false }
    /// A wash waiting for its title's art, and the longest it waits.
    private var held: UIImage?
    private var holdEnd: DispatchWorkItem?
    private static let holdSeconds: TimeInterval = 1

    private func hold(_ image: UIImage) {
        held = image
        holdEnd?.cancel()
        let end = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.artReady() }
        }
        holdEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdSeconds, execute: end)
    }

    /// The backdrop's new art began to show, or won't come: the wash waiting on it changes now.
    func artReady() {
        holdEnd?.cancel()
        holdEnd = nil
        guard let image = held else { return }
        held = nil
        show(image)
    }

    private func clear() {
        held = nil
        holdEnd?.cancel()
        holdEnd = nil
        owner = nil
        src = nil
        image = nil
        view.isHidden = true
        shown?.removeFromSuperview()
        shown = nil
    }

    private func drawn(_ id: Int, _ src: String, _ drawn: Bool) {
        reply(["type": "tvos-wash", "id": id, "src": src, "drawn": drawn])
    }

    private func show(_ image: UIImage) {
        self.image = image
        view.isHidden = false
        let next = UIImageView(image: image)
        next.frame = view.bounds
        next.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // Stretched to cover, as the page's canvas was (`object-cover`); smoothed as a canvas is.
        next.contentMode = .scaleAspectFill
        next.layer.magnificationFilter = .linear
        next.frame = picture.bounds
        picture.addSubview(next)
        guard let last = shown, !UIAccessibility.isReduceMotionEnabled else {
            shown?.removeFromSuperview()
            shown = next
            return
        }
        shown = next
        next.alpha = 0
        UIView.animate(withDuration: Self.fadeSeconds, delay: 0, options: [.curveEaseOut]) {
            next.alpha = 1
        } completion: { [weak last] _ in
            last?.removeFromSuperview()
        }
    }
}
