import CoreImage
import UIKit

/**
 * The backdrop the page shows, the hero's or a title page's, drawn by the app at the screen's
 * full 4K in a view beneath the page (patches/web/0048, the page's `tvos-backdrop`). WebKit's
 * process, which holds the page's pictures, is ended for memory long before the app runs short:
 * a 3840-wide backdrop is 33 MB decoded, and the hero fading from one to the next held two or
 * three at once. Here it counts against the app instead.
 *
 * The art is drawn here all the time, and follows the page's scroll here, frame by frame, from
 * WebKit's scroll view: WebKit scrolls the page in this process. The page loads no copy of its own
 * (only one the app can't load), and its background is clear, as the page's colour is drawn here
 * beneath it all (`tvos-page-color`), so the art shows through with no hole cut for it. The page's
 * text, shades and edges stay drawn over the art by the page. Swapped with a copy of the page's as
 * the page moved, the two were both drawn for a moment, which flashed at the art's edges.
 */
@MainActor
final class BackdropStage {
    /// Clips the art to its box; beneath the web view.
    let view = UIView()
    /// The page, whose measure the frames are in.
    weak var web: UIView?
    /// Tells the page a backdrop is drawn, or couldn't be.
    var reply: (Message) -> Void = { _ in }
    /// WebKit's scroll view for the page, whose scroll the art follows.
    weak var scrollView: UIScrollView? {
        didSet {
            scrollWatch = scrollView?.observe(\.contentOffset, options: []) { [weak self] scrollView, _ in
                let y = scrollView.contentOffset.y
                MainActor.assumeIsolated {
                    self?.lastScrolled = CACurrentMediaTime()
                    self?.scrolled(to: y)
                }
            }
        }
    }
    private var scrollWatch: NSKeyValueObservation?
    /// New art is on its way from the server, which the wash waits for (WashStage's `waitForArt`).
    var awaitingArt: Bool { loading != nil }
    /// New art began to show, or won't: the wash for the same title changes with it.
    var artShown: () -> Void = {}

    /// The art in its box.
    private var shown: UIImageView?
    /// Which of the page's backdrops this is (the page numbers each hero and title page it mounts).
    private var owner: Int?
    private var src: String?
    /// The art's box (`frame`) and the part of it within the page's art (`clip`), in the container's points.
    private var box = CGRect.zero
    private var clip = CGRect.zero
    /// How the art's bottom and start fade into the wash beneath, and the frame's own fade in.
    private var edges: (bottom: CGFloat, start: CGFloat, rtl: Bool, frame: CGFloat)?
    /// What the mask in place was made for, so a new title with the same box keeps it.
    private var maskKey: String?
    /// The art `shown` holds, and the art on its way from the server.
    private var shownSrc: String?
    private var loading: String?
    /// Decoded art by address, the newest last: Back to a title or the hero coming round finds it ready.
    private var decoded: [(src: String, image: UIImage)] = []
    private static let keep = 3
    /// A trailer plays in the art's place (the page's `hidden`).
    private var pageHidden = false
    /**
     * How custom CSS shows the art (the page's `opacity`, patches/web/0140): hidden or faded on the
     * art's frame or the boxes up to the art's own, multiplied, which the page's copy would have been
     * drawn at. 1 without custom CSS.
     */
    private var cssAlpha: CGFloat = 1
    /// The alpha the art rests at: none while a trailer plays in its place, else as the CSS has it.
    private var restingAlpha: CGFloat { pageHidden ? 0 : cssAlpha }
    /// Fading in from nothing at its next showing.
    private var appearing = false
    /**
     * How custom CSS places and draws the picture in its box (patches/web/0140, read off the picture's
     * stand-in): `object-fit`, `object-position` (a percentage of the room left, and points), a still
     * `transform` about its `transform-origin`, and `filter`s, which the picture is drawn through once
     * (`filtered`). Without custom CSS: `cover` from the top, untransformed and unfiltered, as before.
     */
    private var fit = "cover"
    private var position = (x: (pct: CGFloat(50), points: CGFloat(0)), y: (pct: CGFloat(0), points: CGFloat(0)))
    private var transform = CGAffineTransform.identity
    private var filters: [Message] = []
    /// The page's pixels in points, as last measured: a picture's own size with `object-fit: none`.
    private var pageScale: CGFloat = 1
    /// The art shown or on its way, by its address and its filters (`key`).
    private var artKey: String?
    /// The art's box, inside `view`, which the picture's fit clips to and its transform moves.
    private let frameView = UIView()
    /// The art as it came, while it's drawn through filters (`loadPlain`).
    private var plain: (src: String, image: UIImage)?
    /// The art's box is pinned to the screen (`fixed`), so the art doesn't follow the page's scroll.
    private var pinned = false
    /**
     * A theme's own masks and `clip-path: inset()`s on the art's boxes (patches/web/0144): each a
     * `linear-gradient()` (a clip's solid, its corners rounded by `radius`) over a box,
     * by where it lies from the art's box (`frame`), in points. The art is drawn through each in turn,
     * one view inside the next, so they multiply, as boxes inside boxes do, and outside a mask's box
     * nothing shows, as CSS clips a masked box's content to it.
     */
    private var themeMasks: [Message] = []
    private var maskViews: [UIView] = []
    private var themeMaskScale: CGFloat = 1

    /// Where the page was scrolled to as the art was placed, and as it last measured, in the scroll view's points.
    private var placedAt: CGFloat?
    private var measuredAt: CGFloat?
    /// The scroll view's offset less the page's own scroll position, learned while it's still.
    private var scrollInset: CGFloat = 0
    private var lastScrolled: CFTimeInterval = 0

    /// As the page's own layers fade (`duration-700`): a new title's art, and off a trailer.
    private static let fadeSeconds: TimeInterval = 0.7
    /// As the page's own layers fade in from nothing (`animate-in`, 400 ms).
    private static let appearSeconds: TimeInterval = 0.4
    /// The width the app draws a backdrop down to: the 4K screen's.
    private static let width = 3840

    init() {
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.clipsToBounds = true
        view.isHidden = true
        frameView.isUserInteractionEnabled = false
        // As the page's picture is: a replaced element's content is clipped to its box.
        frameView.clipsToBounds = true
        view.addSubview(frameView)
    }

    /// The page's `tvos-backdrop`: a backdrop to draw where it says, or `src: null` to put it away.
    func handle(_ message: Message) {
        let id = Int(message.number("id") ?? 0)
        guard let src = message.text("src"), let frame = message.object("frame"),
              let clip = message.object("clip"), let web, let container = view.superview else {
            // Only the backdrop that asked puts itself away: the next page's can ask first. Not faded
            // out: its page is gone at once, and its shades with it, so the art faded with nothing
            // over it, over the next page coming in.
            if owner == nil || owner == id { clear() }
            return
        }
        var scale: CGFloat = 1
        if let page = message.number("pageWidth"), page.isFinite, page > 0, web.bounds.width > 0 {
            scale = web.bounds.width / CGFloat(page)
        }
        func rect(_ object: Message) -> CGRect {
            func number(_ key: String) -> CGFloat {
                guard let value = object.number(key), value.isFinite else { return 0 }
                return CGFloat(min(max(value, -100_000), 100_000)) * scale
            }
            return container.convert(
                CGRect(x: number("x"), y: number("y"), width: max(0, number("width")), height: max(0, number("height"))),
                from: web
            )
        }
        // Another page's art, its page left or under this one (the home page stays mounted beneath a
        // title page, and is put away after it asks, or not at all). Held until this art arrived, the
        // hero's showed over the title page, unshaded, for as long as the title's took to load.
        if owner != id, owner != nil, shown != nil { clear() }
        let wasShown = owner == id && !view.isHidden && shown != nil
        owner = id
        box = rect(frame)
        self.clip = rect(clip)
        // The page's background is clear over the art, so its edges fade here, as the page's masks did.
        let frameFade: CGFloat = {
            guard let value = message.number("frameFade"), value.isFinite, value > 0 else { return 0 }
            return CGFloat(min(value, 10_000)) * scale
        }()
        edges = message.object("fade").map {
            (bottom: CGFloat($0.number("bottom") ?? 0), start: CGFloat($0.number("start") ?? 0),
             rtl: message.flag("rtl") == true, frame: frameFade)
        }
        let fade = wasShown && message.flag("quick") != true && src != self.src
        self.src = src
        // A trailer playing in its place: the art fades off it, and back once it ends.
        pageHidden = message.flag("hidden") == true
        // In a box a theme makes `fixed` (or `sticky`, which the page measures again as it scrolls,
        // patches/web/0144): the art stays where the page measured it, not following the scroll.
        let wasPinned = pinned
        pinned = message.flag("fixed") == true
        if wasPinned, !pinned { placedAt = nil }
        // Custom CSS hiding or fading the art, or rounding its box's corners (patches/web/0140).
        if let opacity = message.number("opacity"), opacity.isFinite {
            cssAlpha = CGFloat(min(max(opacity, 0), 1))
        } else {
            cssAlpha = 1
        }
        roundCorners(message.object("corners"), scale: scale)
        placement(message, scale: scale)
        let key = Self.key(src, self.filters)
        artKey = key
        if !wasShown { appearing = true }
        // Where the page was scrolled to as it measured, which the art follows the scroll on from.
        if let y = message.number("scrollY"), y.isFinite {
            measuredAt = pageScroll(CGFloat(min(max(y, -1_000_000), 1_000_000)) * scale)
        } else {
            measuredAt = nil
        }
        applyAlpha(animated: wasShown)
        if let image = decoded.first(where: { $0.src == key })?.image {
            show(image, src: key, fade: fade)
            drawn(id, src)
            return
        }
        // Asked again while it loads: the load on its way shows it, where the page now says, with the
        // crossfade the first ask began. A second load made a second copy, shown at once over the
        // crossfade, which cut it short: a flash.
        if loading == key { return }
        loading = key
        let through = self.filters
        loadPlain(src, keep: !through.isEmpty) { [weak self] image in
            guard let self else { return }
            // Through the theme's filters once, off the main thread, at the picture's own pixels for
            // each of the page's: a blur's radius is the page's.
            let pixelsPerPoint = image.map { $0.size.width / max(self.placed($0.size).width, 1) } ?? 1
            Self.filtered(image, through, pixelsPerPoint: pixelsPerPoint, scale: scale) { [weak self] image in
                guard let self else { return }
                if self.loading == key { self.loading = nil }
                guard self.owner == id, self.src == src, self.artKey == key else { return self.artShown() }
                guard let image else {
                    // The page loads and draws its own copy in its place.
                    self.reply(["type": "tvos-backdrop", "id": id, "src": src, "failed": true])
                    return self.artShown()
                }
                self.remember(key, image)
                self.show(image, src: key, fade: fade)
                self.drawn(id, src)
            }
        }
    }

    /**
     * The art as it came, from `plain` where it's the one kept, else loaded, and kept there when it's
     * to be filtered (`keep`): a theme's filters changing make the filtered copy again from it, with no
     * new load and decode. One picture at most, and none while the art is drawn unfiltered.
     */
    private func loadPlain(_ src: String, keep: Bool, done: @escaping (UIImage?) -> Void) {
        if !keep { plain = nil }
        if let plain, plain.src == src { return done(plain.image) }
        load(src) { [weak self] image in
            if keep, let image { self?.plain = (src, image) }
            done(image)
        }
    }

    /// The art's address and the filters it's drawn through, as one: the same art filtered otherwise
    /// is made again.
    private static func key(_ src: String, _ filters: [Message]) -> String {
        guard !filters.isEmpty, let text = JSON.key(filters) else { return src }
        return src + " " + text
    }

    /// The page's `fit`, `position`, `transform`, `origin` and `filters` (patches/web/0140).
    private func placement(_ message: Message, scale: CGFloat) {
        pageScale = scale
        let fits: Set<String> = ["cover", "contain", "fill", "none", "scale-down"]
        fit = message.text("fit").flatMap { fits.contains($0) ? $0 : nil } ?? "cover"
        func part(_ spec: Message?, _ pct: CGFloat) -> (pct: CGFloat, points: CGFloat) {
            let p = spec?.number("pct") ?? Double(pct)
            let px = spec?.number("px") ?? 0
            guard p.isFinite, px.isFinite else { return (pct, 0) }
            return (CGFloat(min(max(p, -10_000), 10_000)), CGFloat(min(max(px, -100_000), 100_000)) * scale)
        }
        let at = message.object("position")
        position = (part(at?.object("x"), 50), part(at?.object("y"), 0))
        // CSS's 2D matrix, `matrix(a, b, c, d, e, f)`, about the origin, in the box's own measure.
        let m = (message["transform"] as? [Any])?.compactMap { ($0 as? NSNumber)?.doubleValue } ?? []
        if m.count == 6, m.allSatisfy({ $0.isFinite && abs($0) < 100_000 }) {
            let origin = message.object("origin")
            let o = CGPoint(x: CGFloat(origin?.number("x") ?? 0) * scale, y: CGFloat(origin?.number("y") ?? 0) * scale)
            let matrix = CGAffineTransform(a: m[0], b: m[1], c: m[2], d: m[3], tx: m[4] * scale, ty: m[5] * scale)
            // UIKit turns a view about its centre: moved there from the origin and back.
            let c = CGPoint(x: box.width / 2, y: box.height / 2)
            transform = CGAffineTransform(translationX: c.x - o.x, y: c.y - o.y)
                .concatenating(matrix)
                .concatenating(CGAffineTransform(translationX: o.x - c.x, y: o.y - c.y))
        } else {
            transform = .identity
        }
        filters = Array(message.list("filters").prefix(8))
        themeMasks = Array(message.list("masks").prefix(4))
        themeMaskScale = scale
    }

    /// The theme's masks (`themeMasks`), laid over the art's box as it now lies in `view`.
    private func applyThemeMasks() {
        if maskViews.count != themeMasks.count {
            frameView.removeFromSuperview()
            maskViews.forEach { $0.removeFromSuperview() }
            maskViews = themeMasks.map { _ in
                let wrap = UIView()
                wrap.isUserInteractionEnabled = false
                return wrap
            }
            var parent: UIView = view
            for wrap in maskViews {
                parent.addSubview(wrap)
                parent = wrap
            }
            parent.addSubview(frameView)
        }
        let origin = CGPoint(x: box.minX - clip.minX, y: box.minY - clip.minY)
        for (wrap, spec) in zip(maskViews, themeMasks) {
            wrap.frame = CGRect(origin: .zero, size: clip.size)
            func number(_ key: String) -> CGFloat {
                guard let value = spec.number(key), value.isFinite else { return 0 }
                return CGFloat(min(max(value, -100_000), 100_000)) * themeMaskScale
            }
            let rect = CGRect(x: origin.x + number("x"), y: origin.y + number("y"),
                              width: max(number("width"), 1), height: max(number("height"), 1))
            // The mask: the box, clipped to it (a theme's `clip-path: inset(… round …)` comes as a solid
            // one, its corners rounded), holding a gradient straight down a band as long as CSS's line and
            // as wide as the box is across it, turned to the angle about the box's centre (CSS's 180deg
            // is straight down): a gradient layer's own line at an angle, in its unit square stretched
            // over a wide box, skews its bands off square to the line.
            let holder = wrap.layer.mask ?? CALayer()
            let shade = (holder.sublayers?.first as? CAGradientLayer) ?? CAGradientLayer()
            if shade.superlayer == nil { holder.addSublayer(shade) }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            holder.frame = rect
            holder.masksToBounds = true
            let radius = min(number("radius"), min(rect.width, rect.height) / 2)
            holder.cornerRadius = max(radius, 0)
            let raw = (spec.number("angle") ?? 180) * .pi / 180
            let angle = raw.isFinite ? raw : .pi
            let dx = CGFloat(sin(angle)), dy = CGFloat(-cos(angle))
            let length = abs(rect.width * dx) + abs(rect.height * dy)
            let across = abs(rect.width * dy) + abs(rect.height * dx)
            shade.setAffineTransform(.identity)
            shade.bounds = CGRect(x: 0, y: 0, width: max(across, 1), height: max(length, 1))
            shade.position = CGPoint(x: rect.width / 2, y: rect.height / 2)
            shade.setAffineTransform(CGAffineTransform(rotationAngle: CGFloat(angle) - .pi))
            shade.startPoint = CGPoint(x: 0.5, y: 0)
            shade.endPoint = CGPoint(x: 0.5, y: 1)
            let stops = spec.list("stops")
            shade.colors = stops.map { UIColor(white: 0, alpha: CGFloat(min(max($0.number("a") ?? 1, 0), 1))).cgColor }
            shade.locations = stops.map { NSNumber(value: min(max($0.number("at") ?? 0, 0), 1)) }
            wrap.layer.mask = holder
            CATransaction.commit()
        }
    }

    /// Where the picture lies in its box, by the box's own measure, as `object-fit` and `object-position` place it.
    private func placed(_ size: CGSize) -> CGRect {
        let wide = box.width / max(size.width, 1)
        let high = box.height / max(size.height, 1)
        // `none` is the picture's own size, its pixels the page's.
        let own = CGSize(width: size.width * pageScale, height: size.height * pageScale)
        var drawn: CGSize
        switch fit {
        case "fill":
            drawn = box.size
        case "contain":
            drawn = CGSize(width: size.width * min(wide, high), height: size.height * min(wide, high))
        case "none":
            drawn = own
        case "scale-down":
            let k = min(wide, high)
            drawn = own.width < size.width * k ? own : CGSize(width: size.width * k, height: size.height * k)
        default:
            drawn = CGSize(width: size.width * max(wide, high), height: size.height * max(wide, high))
        }
        let x = (box.width - drawn.width) * position.x.pct / 100 + position.x.points
        let y = (box.height - drawn.height) * position.y.pct / 100 + position.y.points
        return CGRect(x: x, y: y, width: drawn.width, height: drawn.height)
    }

    /// Only touched on `filterQueue`. In sRGB, as CSS's filters work.
    nonisolated private static let filterContext = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        .cacheIntermediates: false,
    ])
    nonisolated private static let filterQueue = DispatchQueue(label: "io.github.aiostreams.backdrop-filter", qos: .userInitiated)

    /**
     * The picture drawn through CSS's filters, in their order: `blur`, `brightness`, `contrast`,
     * `saturate`, `grayscale`, `sepia`, `hue-rotate` and `invert`, as the page sends them (the others,
     * `drop-shadow` and `url()`, it leaves out). tvOS has no filters on a layer, so it's drawn once, and
     * the filtered copy is kept in place of the plain one. Called back on the main thread.
     */
    private static func filtered(_ image: UIImage?, _ filters: [Message], pixelsPerPoint: CGFloat, scale: CGFloat,
                                 done: @escaping (UIImage?) -> Void) {
        guard let image, !filters.isEmpty, let cg = image.cgImage else { return done(image) }
        filterQueue.async {
            var out = CIImage(cgImage: cg)
            let extent = out.extent
            let matrix = { (input: CIImage, k: CGFloat, bias: CGFloat) in
                input.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: k, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: k, w: 0),
                    "inputBiasVector": CIVector(x: bias, y: bias, z: bias, w: 0),
                ])
            }
            for filter in filters {
                let raw = filter.number("value") ?? 0
                guard raw.isFinite else { continue }
                let v = CGFloat(raw)
                switch filter.text("name") {
                case "blur":
                    let radius = min(v * scale * pixelsPerPoint, 500)
                    if radius > 0 {
                        out = out.clampedToExtent().applyingGaussianBlur(sigma: Double(radius)).cropped(to: extent)
                    }
                case "brightness":
                    out = matrix(out, max(v, 0), 0)
                case "contrast":
                    out = matrix(out, max(v, 0), 0.5 * (1 - max(v, 0)))
                case "saturate":
                    out = out.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: max(v, 0)])
                case "grayscale":
                    out = out.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1 - min(max(v, 0), 1)])
                case "sepia":
                    out = out.applyingFilter("CISepiaTone", parameters: [kCIInputIntensityKey: min(max(v, 0), 1)])
                case "hue-rotate":
                    out = out.applyingFilter("CIHueAdjust", parameters: [kCIInputAngleKey: v * .pi / 180])
                case "invert":
                    let k = min(max(v, 0), 1)
                    out = matrix(out, 1 - 2 * k, k)
                default:
                    continue
                }
            }
            let made = filterContext.createCGImage(out.cropped(to: extent), from: extent).map { UIImage(cgImage: $0) }
            DispatchQueue.main.async { done(made ?? image) }
        }
    }

    /// The page's scroll position (in the scroll view's points) as WebKit's scroll view has it.
    private func pageScroll(_ points: CGFloat) -> CGFloat {
        if let scrollView, CACurrentMediaTime() - lastScrolled > 0.25 {
            scrollInset = scrollView.contentOffset.y - points
        }
        return points + scrollInset
    }

    /// The page scrolled: the art moves with it, frame by frame, unless its box is pinned to the screen.
    private func scrolled(to y: CGFloat) {
        guard !view.isHidden, !pinned, let placedAt else { return }
        let moved = y - placedAt
        guard abs(view.frame.origin.y - (clip.minY - moved)) >= 0.25 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.frame = clip.offsetBy(dx: 0, dy: -moved)
        CATransaction.commit()
    }

    /// For the app menu: what's drawn, where, and how its edges fade.
    var summary: String {
        guard !view.isHidden, shown != nil else { return "none" }
        let fades = edges.map {
            "fades bottom \($0.bottom), start \($0.start)" + ($0.frame > 0 ? ", frame \(Int($0.frame)) pt" : "")
        } ?? "no fades"
        let place = "\(Int(clip.minX)),\(Int(clip.minY)) \(Int(clip.width))x\(Int(clip.height))"
        let mask = FadeMask.sample(view.layer.mask, clip: CGRect(origin: .zero, size: clip.size),
                                   rtl: edges?.rtl == true)
        var css = "fit \(fit)"
        if !transform.isIdentity { css += ", transformed" }
        if !filters.isEmpty { css += ", \(filters.count) filter" + (filters.count == 1 ? "" : "s") }
        if !themeMasks.isEmpty { css += ", \(themeMasks.count) theme mask" + (themeMasks.count == 1 ? "" : "s") }
        return "shown at \(place), \(fades), \(mask), alpha \(String(format: "%.2f", view.alpha)), \(css), \(decoded.count) decoded"
    }

    /// The page reloaded, or its process ended: nothing of its stays.
    func reset() {
        clear()
        decoded.removeAll()
        plain = nil
    }

    /**
     * Gone at once. The page tells the app as it takes the art's box down, before WebKit draws it
     * without it (patches/web/0065), and the shades it draws over the art are in the page's colour,
     * which the app draws beneath it all: the art gone a moment early shows nothing. Held two frames
     * more on a copy, it showed bare after the page and its shades had gone, a flash opening a cast
     * member from a title page, and an unshaded moment going back from one.
     */
    private func clear() {
        owner = nil
        src = nil
        edges = nil
        maskKey = nil
        let picture = shown
        shown = nil
        shownSrc = nil
        loading = nil
        placedAt = nil
        measuredAt = nil
        appearing = false
        pageHidden = false
        cssAlpha = 1
        artKey = nil
        pinned = false
        fit = "cover"
        position = ((50, 0), (0, 0))
        transform = .identity
        filters = []
        themeMasks = []
        applyThemeMasks()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frameView.transform = .identity
        picture?.removeFromSuperview()
        view.layer.mask = nil
        view.layer.cornerRadius = 0
        view.layer.maskedCorners = []
        view.isHidden = true
        view.layer.removeAnimation(forKey: "opacity")
        view.alpha = 1
        CATransaction.commit()
        // No art coming now: a wash waiting on it changes at once.
        artShown()
    }

    private func drawn(_ id: Int, _ src: String) {
        reply(["type": "tvos-backdrop", "id": id, "src": src, "drawn": true])
    }

    private func show(_ image: UIImage, src: String, fade: Bool) {
        view.frame = clip
        view.isHidden = false
        // Where the page measured from; then on to where the scroll is now, if it moved since.
        placedAt = measuredAt ?? scrollView?.contentOffset.y
        if let y = scrollView?.contentOffset.y { scrolled(to: y) }
        // From nothing: faded in, as the page's own layers came in.
        if appearing {
            appearing = false
            if !pageHidden {
                view.layer.removeAnimation(forKey: "opacity")
                view.alpha = 0
                let alpha = restingAlpha
                UIView.animate(withDuration: Self.appearSeconds, delay: 0, options: [.curveEaseOut]) { [view] in
                    view.alpha = alpha
                }
            }
        }
        // Made again only when its size or fades change: each new title asks again with the same.
        // How far in from the clip's start edge the frame starts: its fade is measured from there.
        let frameAt = edges?.rtl == true ? clip.maxX - box.maxX : box.minX - clip.minX
        let maskKey = edges.map { "\(clip.size) \($0.bottom) \($0.start) \($0.rtl) \($0.frame) \(frameAt)" }
        if maskKey != self.maskKey || (maskKey != nil && view.layer.mask == nil) {
            self.maskKey = maskKey
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            view.layer.mask = edges.map {
                FadeMask.layer(size: clip.size, clip: CGRect(origin: .zero, size: clip.size),
                               bottom: $0.bottom, start: $0.start, rtl: $0.rtl,
                               frameEdge: $0.frame > 0 ? (x: frameAt, width: $0.frame) : nil)
            }
            CATransaction.commit()
        }
        // The art's box, turned by a theme's transform about its origin, and the art in it as its
        // `object-fit` and `object-position` place it: by default it covers the box from the top, as the
        // page's `object-cover object-top`.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frameView.transform = .identity
        frameView.bounds = CGRect(origin: .zero, size: box.size)
        frameView.center = CGPoint(x: box.midX - clip.minX, y: box.midY - clip.minY)
        frameView.transform = transform
        CATransaction.commit()
        applyThemeMasks()
        let spot = self.placed(image.size)
        // The same art, already shown or dissolving in: only moved, whichever copy of it this is.
        if let shown, shownSrc == src {
            shown.frame = spot
            return
        }
        shownSrc = src
        defer { artShown() }
        guard let shown else {
            let next = UIImageView(image: image)
            next.frame = spot
            next.contentMode = .scaleToFill
            frameView.addSubview(next)
            shown = next
            return
        }
        // One picture view, dissolving from a snapshot of the last art into the new.
        guard fade else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            shown.image = image
            shown.frame = spot
            CATransaction.commit()
            return
        }
        UIView.transition(with: shown, duration: Self.fadeSeconds,
                          options: [.transitionCrossDissolve, .curveEaseOut, .beginFromCurrentState]) {
            shown.image = image
            shown.frame = spot
        }
    }

    /**
     * The art's box rounded as custom CSS rounds the page's (patches/web/0140): each corner's radius in
     * the page's measure, or none. Core Animation rounds one radius, so the largest is used, on the
     * corners that have one. The fades' mask, if any, applies over the rounding.
     */
    private func roundCorners(_ corners: Message?, scale: CGFloat) {
        func radius(_ key: String) -> CGFloat {
            guard let value = corners?.number(key), value.isFinite, value > 0 else { return 0 }
            return CGFloat(min(value, 10_000)) * scale
        }
        let (tl, tr, br, bl) = (radius("tl"), radius("tr"), radius("br"), radius("bl"))
        var mask: CACornerMask = []
        if tl > 0 { mask.insert(.layerMinXMinYCorner) }
        if tr > 0 { mask.insert(.layerMaxXMinYCorner) }
        if br > 0 { mask.insert(.layerMaxXMaxYCorner) }
        if bl > 0 { mask.insert(.layerMinXMaxYCorner) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.layer.cornerRadius = max(tl, tr, br, bl)
        view.layer.maskedCorners = mask
        CATransaction.commit()
    }

    /// Unseen while a trailer plays in its place, faded off it and back; else as custom CSS shows it.
    private func applyAlpha(animated: Bool) {
        let alpha = restingAlpha
        guard view.alpha != alpha else { return }
        if animated {
            UIView.animate(withDuration: Self.fadeSeconds, delay: 0,
                           options: [.curveEaseOut, .beginFromCurrentState]) { [view] in
                view.alpha = alpha
            }
        } else {
            view.layer.removeAnimation(forKey: "opacity")
            view.alpha = alpha
        }
    }

    /**
     * tvOS is short of memory: the decoded art kept for coming back to goes, all but what shows, each a
     * screen's worth of 4K (about 33 MB). Art that's wanted again is decoded again.
     */
    func trim() {
        decoded.removeAll { $0.src != src }
        if let kept = plain, kept.src != src { plain = nil }
    }

    private func remember(_ src: String, _ image: UIImage) {
        decoded.removeAll { $0.src == src }
        decoded.append((src, image))
        if decoded.count > Self.keep { decoded.removeFirst(decoded.count - Self.keep) }
    }

    /// The art at up to the screen's width, decoded off the main thread, asked of the server at that width.
    private func load(_ src: String, done: @escaping (UIImage?) -> Void) {
        guard var parts = URLComponents(string: src) else { return done(nil) }
        if let items = parts.queryItems,
           let asked = items.first(where: { $0.name == "maxWidth" }).flatMap({ Int($0.value ?? "") }),
           asked < Self.width {
            parts.queryItems = items.map { $0.name == "maxWidth" ? URLQueryItem(name: "maxWidth", value: String(Self.width)) : $0 }
        }
        guard let address = parts.url else { return done(nil) }
        ImageFit.fit(address, width: Self.width) { data, _ in
            let image = data.flatMap { UIImage(data: $0)?.preparingForDisplay() }
            DispatchQueue.main.async { done(image) }
        }
    }
}
