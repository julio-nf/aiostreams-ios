import ImageIO
import UIKit

/**
 * A theme's background behind the whole page, drawn by the app beneath the wash and the backdrop
 * (patches/web/0143, the page's `tvos-page-art`). The page's background box (`[data-ui=page-background]`)
 * is hidden while the app draws the page's colour, which saves its layer the screen's size and the
 * layers the page over it took for overlapping it, and the page's `body` is kept clear so a theme's
 * paint there doesn't cover the app's art (BridgeScript). A theme's picture or gradient on either went
 * with them. The page reads them and the app draws them here instead, in the app's memory: a 4K
 * picture is about 32 MB, which WebKit's process, ended for memory long before the app's, doesn't hold.
 *
 * Each box's layers come as the page's CSS lists them, the topmost first: `url()` pictures, with their
 * `background-size` (`cover`, `contain`, lengths and percentages), `background-position` and
 * `background-repeat`, and `linear-gradient()`s with colour stops at percentages. The page leaves out
 * any other kind (radial and conic gradients, `image-set()`), and blend modes aren't followed. The
 * background box is the screen's size; a body layer that isn't `background-attachment: fixed` is laid
 * on the page's document and moves with its scroll, as a browser draws it.
 */
@MainActor
final class PageArtStage {
    let view = UIView()
    /// Tells the page its backgrounds are drawn, or couldn't be, so it shows its own where it can.
    var reply: (Message) -> Void = { _ in }

    /**
     * From the bottom: the page's `body` (its colour, then its layers), the page's colour
     * (`tvos-page-color`, with its alpha: a see-through one dims the body's wallpaper, as it's painted
     * over it in a browser), and the background box's layers. All over the root view's black.
     */
    private let body = UIView()
    private let colour = UIView()
    private let page = UIView()
    /**
     * The page's document's height in points while any body layer scrolls with it, else nil. Each such
     * layer is laid in a box of its own that size (`scrollers`), moved with the page's scroll, and a
     * pattern repeating down it in a box the screen's height and one tile (`scrollTiles`), moved by
     * whole tiles: a pattern drawn the document's height would be hundreds of MB.
     */
    private var documentHeight: CGFloat?
    private var scrollers: [UIView] = []
    private var scrollTiles: [(view: UIView, startY: CGFloat, height: CGFloat)] = []
    /// Gradients down a body that scrolls, the screen's size, with their line's ends on the document.
    private var scrollGradients: [(layer: CAGradientLayer, start: CGPoint, end: CGPoint)] = []
    /// WebKit's scroll view for the page, whose scroll a body's background that scrolls follows.
    weak var scrollView: UIScrollView? {
        didSet {
            scrollWatch = scrollView?.observe(\.contentOffset, options: []) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.followScroll() }
            }
        }
    }
    private var scrollWatch: NSKeyValueObservation?
    private var lastScroll: CGFloat?
    /// The page's newest ask: an older one's pictures arriving late are dropped.
    private var asked = 0
    /// Layers drawn in either box, which with the page's colour show the view.
    private var hasLayers = false
    /// The last ask's layers, less the document's height, which alone changing needs no new pictures.
    private var drawnKey: String?
    /// New backgrounds asked for, so only the newest one's drawing clears `drawingKey`.
    private var freshAsks = 0
    /// The background box's `::before` and `::after` as last drawn, whose alpha a fade alone sets.
    private var parts: [String: UIView] = [:]
    /// The document's height and whether every layer was drawn, as last laid out.
    private var drawnHeight: Double?
    private var drawnAll = false

    /// A box's opacity as the page sends it.
    private static func alpha(_ spec: Message?) -> CGFloat {
        let opacity = spec?.number("opacity") ?? 1
        return CGFloat(opacity.isFinite ? min(max(opacity, 0), 1) : 1)
    }
    /// Pictures by address, the newest last, so the page reading its CSS again loads none again.
    private var decoded: [(src: String, image: UIImage)] = []
    /// Two of each: a picture can be up to about 66 MB decoded and a tile 33 MB, and the Apple TV HD
    /// still runs tvOS 17 on 2 GB, beside the backdrops' own (BackdropStage).
    private static let keep = 2
    /// Tiles made for patterns, by picture and size, so the layers laid again make none again.
    private var tiles: [(key: String, image: UIImage)] = []
    /// The width the app draws a picture down to: the 4K screen's.
    nonisolated private static let width = 3840
    /// The most pixels a pattern's tile is drawn with, a 4K screen's: a larger one is drawn softer.
    private static let tilePixels: CGFloat = 3840 * 2160
    /// The largest a layer is laid out, in points, either way.
    private static let largest: CGFloat = 200_000
    /// For the app menu's report.
    private(set) var summary = "none"

    /**
     * Set while a theme's new background is drawn, and cleared a moment after: found set as the app
     * starts, the app ended as it drew one, and starts with custom CSS off (`endedWhileDrawing`), since
     * custom CSS comes back with the account on every launch, and safe mode only hears of the page's
     * process ending, not the app's.
     */
    nonisolated private static let drawingKey = "aiostreams.pageArtDrawing"

    /// Whether the last launch ended while drawing a theme's background; asked once, as the app starts.
    static func endedWhileDrawing() -> Bool {
        let ended = UserDefaults.standard.bool(forKey: drawingKey)
        UserDefaults.standard.removeObject(forKey: drawingKey)
        return ended
    }

    init() {
        // Leaving the app as a background is drawn isn't ending as it's drawn.
        NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification,
                                               object: nil, queue: .main) { _ in
            UserDefaults.standard.removeObject(forKey: PageArtStage.drawingKey)
        }
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.clipsToBounds = true
        view.isHidden = true
        for box in [body, colour, page] {
            box.frame = view.bounds
            box.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            box.isUserInteractionEnabled = false
            box.clipsToBounds = true
            view.addSubview(box)
        }
    }

    /// The page reloaded, or its process ended: nothing of its stays.
    func reset() {
        asked += 1
        clear()
        decoded.removeAll()
        tiles.removeAll()
        colour.backgroundColor = nil
        updateShown()
    }

    /**
     * The page's colour, as `tvos-page-color` sends it with its alpha (`tint`), drawn between the body's
     * layers and the background box's; nil for none, which leaves the root view's black.
     */
    func setColour(_ color: UIColor?) {
        colour.backgroundColor = color
        updateShown()
    }

    private func updateShown() {
        view.isHidden = !hasLayers && colour.backgroundColor == nil
    }

    /// The body's layers that scroll, moved with the page as WebKit scrolls it.
    private func followScroll(placing: Bool = false) {
        guard documentHeight != nil, let scrollView else { return }
        let y = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
        if !placing, let lastScroll, abs(lastScroll - y) < 0.25 { return }
        lastScroll = y
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for scroller in scrollers { scroller.frame.origin.y = -y }
        for tile in scrollTiles where tile.height > 0 {
            // A tile's top at or above the screen's, where the pattern lies on the document.
            let at = tile.startY - y
            tile.view.frame.origin.y = at - (at / tile.height).rounded(.up) * tile.height
        }
        let window = body.bounds.size
        if window.width > 0, window.height > 0 {
            for shade in scrollGradients {
                shade.layer.startPoint = CGPoint(x: shade.start.x / window.width, y: (shade.start.y - y) / window.height)
                shade.layer.endPoint = CGPoint(x: shade.end.x / window.width, y: (shade.end.y - y) / window.height)
            }
        }
        CATransaction.commit()
    }

    /// The page's `tvos-page-art`: each box's opacity and layers, or none.
    func handle(_ message: Message) {
        let id = Int(message.number("id") ?? 0)
        asked = id
        let bodySpec = message.object("body")
        let pageSpec = message.object("page")
        var layers: [Message] = bodySpec?.list("layers") ?? []
        layers += pageSpec?.list("layers") ?? []
        layers += pageSpec?.object("before")?.list("layers") ?? []
        layers += pageSpec?.object("after")?.list("layers") ?? []
        guard !layers.isEmpty || bodySpec?.object("color") != nil else {
            clear()
            return
        }
        var scale: CGFloat = 1
        if let pageWidth = message.number("pageWidth"), pageWidth.isFinite, pageWidth > 0, view.bounds.width > 0 {
            scale = view.bounds.width / CGFloat(pageWidth)
        }
        // The document's height alone changing, as a grid loads more, lays the layers again from the
        // pictures and tiles kept: nothing new is loaded or drawn.
        // Nor its opacity: a theme fading the page, followed frame by frame (patches/web/0144), only
        // changes the boxes' alpha.
        var unchanged = message
        if var body = bodySpec {
            body.removeValue(forKey: "height")
            body.removeValue(forKey: "opacity")
            unchanged["body"] = body
        }
        if var page = pageSpec {
            page.removeValue(forKey: "opacity")
            // And its `::before`'s and `::after`'s, each fading on its own.
            for name in ["before", "after"] {
                guard var part = page.object(name) else { continue }
                part.removeValue(forKey: "opacity")
                page[name] = part
            }
            unchanged["page"] = page
        }
        unchanged.removeValue(forKey: "id")
        let key = JSON.key(unchanged)
        let fresh = key != drawnKey
        let height = bodySpec?.number("height")
        if !fresh, height == drawnHeight {
            body.alpha = Self.alpha(bodySpec)
            page.alpha = Self.alpha(pageSpec)
            for (name, holder) in parts { holder.alpha = Self.alpha(pageSpec?.object(name)) }
            reply(["type": "tvos-page-art", "id": id, "drawn": drawnAll])
            return
        }
        // Set before the pictures load and decode, which can be what runs the app out of memory too.
        if fresh {
            freshAsks += 1
            UserDefaults.standard.set(true, forKey: Self.drawingKey)
        }
        let mine = freshAsks
        // Every picture first, so the boxes change at once, not a picture at a time.
        let sources = Set(layers.filter { $0.text("kind") == "image" }.compactMap { $0.text("src") })
        showing = sources
        let group = DispatchGroup()
        let batch = Batch()
        for src in sources {
            if let image = decoded.first(where: { $0.src == src })?.image {
                batch.loaded[src] = image
                continue
            }
            group.enter()
            Self.load(src) { image in
                // Gathered on the main thread only.
                DispatchQueue.main.async {
                    if let image { batch.loaded[src] = image }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                // Cleared once Core Animation has drawn it too, unless a newer background is on its way
                // by then (at launch, community CSS items come in a moment after the first read), whose
                // own clears it.
                if fresh {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                        MainActor.assumeIsolated {
                            guard self == nil || self?.freshAsks == mine else { return }
                            UserDefaults.standard.removeObject(forKey: Self.drawingKey)
                        }
                    }
                }
                guard let self, self.asked == id else { return }
                let loaded = batch.loaded
                for (src, image) in loaded { self.remember(src, image) }
                self.body.backgroundColor = Self.color(bodySpec?.object("color"))
                let points = height.flatMap { $0.isFinite && $0 > 0 ? CGFloat($0) * scale : nil }
                self.documentHeight = points.map { min(max($0, self.body.bounds.height), Self.largest) }
                let bodyMade = self.fill(self.body, bodySpec, images: loaded, scale: scale)
                var pageMade = self.fill(self.page, pageSpec, images: loaded, scale: scale)
                // The background box's `::before` and `::after` over its own layers, each the box's size
                // and with its own opacity, as a theme's wallpaper or overlay there is (patches/web/0144).
                self.parts = [:]
                for name in ["before", "after"] {
                    guard let part = pageSpec?.object(name) else { continue }
                    let holder = UIView(frame: self.page.bounds)
                    holder.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                    holder.isUserInteractionEnabled = false
                    let made = self.fill(holder, part, images: loaded, scale: scale)
                    self.page.addSubview(holder)
                    self.parts[name] = holder
                    pageMade.drawn += made.drawn
                    pageMade.missing += made.missing
                }
                let drawnLayers = bodyMade.drawn + pageMade.drawn
                let missing = bodyMade.missing + pageMade.missing
                self.hasLayers = drawnLayers > 0 || self.body.backgroundColor != nil
                self.followScroll(placing: true)
                self.updateShown()
                self.drawnKey = key
                self.drawnHeight = height
                self.drawnAll = drawnLayers > 0 && missing == 0
                var summary = "none"
                if drawnLayers > 0 {
                    summary = self.scrollers.isEmpty && self.scrollTiles.isEmpty ? "" : "body scrolls, "
                    summary += "\(drawnLayers) layer" + (drawnLayers == 1 ? "" : "s")
                    if missing > 0 { summary += ", \(missing) picture" + (missing == 1 ? "" : "s") + " couldn't load" }
                    summary += ", body alpha " + String(format: "%.2f", self.body.alpha)
                    summary += ", background alpha " + String(format: "%.2f", self.page.alpha)
                }
                self.summary = summary
                // Drawn only when every layer is: otherwise the page keeps its own where it shows it.
                self.reply(["type": "tvos-page-art", "id": id, "drawn": drawnLayers > 0 && missing == 0])
            }
        }
    }

    /// The boxes' layers go; the page's colour, which comes on its own, stays.
    private func clear() {
        for box in [body, page] {
            box.subviews.forEach { $0.removeFromSuperview() }
        }
        scrollers = []
        scrollTiles = []
        scrollGradients = []
        parts = [:]
        documentHeight = nil
        lastScroll = nil
        drawnKey = nil
        drawnHeight = nil
        drawnAll = false
        body.alpha = 1
        page.alpha = 1
        body.backgroundColor = nil
        hasLayers = false
        updateShown()
        summary = "none"
    }

    /// An `{r, g, b, a}` colour as the page reads it off a canvas pixel, or nil for none or clear.
    static func color(_ spec: Message?) -> UIColor? {
        guard let spec else { return nil }
        let channel = { (name: String) in CGFloat(min(max(spec.number(name) ?? 0, 0), 255)) / 255 }
        let alpha = CGFloat(min(max(spec.number("a") ?? 0, 0), 1))
        return alpha > 0 ? UIColor(red: channel("r"), green: channel("g"), blue: channel("b"), alpha: alpha) : nil
    }

    /**
     * A box's layers drawn afresh, bottom first, as the page's CSS lists them top first, each in its
     * place among the others: on the body, one that scrolls in a box of its own the document's size,
     * moved with the page, and a pattern repeating down it in one the screen's height (`followScroll`).
     */
    private func fill(_ box: UIView, _ spec: Message?, images: [String: UIImage], scale: CGFloat)
        -> (drawn: Int, missing: Int) {
        box.subviews.forEach { $0.removeFromSuperview() }
        if box === body {
            scrollers = []
            scrollTiles = []
            scrollGradients = []
        }
        box.alpha = Self.alpha(spec)
        var drawn = 0
        var missing = 0
        for layer in (spec?.list("layers") ?? []).prefix(8).reversed() {
            let scrolls = box === body && layer.flag("fixed") != true ? documentHeight : nil
            let area = CGSize(width: box.bounds.width, height: scrolls ?? box.bounds.height)
            let made: UIView?
            var tiled: (startY: CGFloat, height: CGFloat)?
            switch layer.text("kind") {
            case "image":
                guard let src = layer.text("src"), let image = images[src] else {
                    missing += 1
                    continue
                }
                let laid = picture(image, src: src, layer, in: area, scale: scale, scrolling: scrolls != nil)
                made = laid.view
                tiled = laid.tiledDown
            case "linear":
                let laid = gradient(layer, in: area, scrolling: scrolls != nil)
                made = laid?.view
                if let line = laid?.scrolled, let view = laid?.view {
                    scrollGradients.append((view.layer as! CAGradientLayer, line.start, line.end))
                    box.addSubview(view)
                    drawn += 1
                    continue
                }
            default:
                made = nil
            }
            guard let made else { continue }
            drawn += 1
            if let tiled {
                box.addSubview(made)
                scrollTiles.append((made, tiled.startY, tiled.height))
            } else if scrolls != nil {
                let scroller = UIView(frame: CGRect(origin: .zero, size: area))
                scroller.isUserInteractionEnabled = false
                scroller.addSubview(made)
                box.addSubview(scroller)
                scrollers.append(scroller)
            } else {
                box.addSubview(made)
            }
        }
        return (drawn, missing)
    }

    /// A length the page measured: pixels of its own, and a percentage of `whole`.
    private static func length(_ spec: Message?, of whole: CGFloat, scale: CGFloat) -> CGFloat? {
        guard let spec else { return nil }
        let px = spec.number("px") ?? 0
        let pct = spec.number("pct") ?? 0
        guard px.isFinite, pct.isFinite else { return nil }
        return CGFloat(min(max(px, -100_000), 100_000)) * scale + CGFloat(min(max(pct, -10_000), 10_000)) / 100 * whole
    }

    /**
     * A picture placed and sized as the page's CSS has it, in a box of `size`. Tiled only along a side
     * it's smaller than its box on, as only there does a repeat show another copy: a `cover` picture,
     * which `background-repeat`'s default leaves repeating, is one picture, drawn as it is. A tile is
     * drawn at most a 4K screen's pixels. Down a body that scrolls (`scrolling`), a pattern repeating
     * down is the screen's height and one tile, with where it starts on the document (`tiledDown`).
     */
    private func picture(_ image: UIImage, src: String, _ layer: Message, in size: CGSize, scale: CGFloat,
                         scrolling: Bool) -> (view: UIView, tiledDown: (startY: CGFloat, height: CGFloat)?) {
        // Its own size in the page's pixels, as CSS takes a picture with no size given: the original's,
        // which a shrunk one keeps as its size (`picture(from:)`).
        let natural = CGSize(width: max(image.size.width, 1) * scale,
                             height: max(image.size.height, 1) * scale)
        var drawn = natural
        let fit = layer.object("size")
        switch fit?.text("mode") {
        case "cover", "contain":
            let wide = size.width / natural.width
            let high = size.height / natural.height
            let k = fit?.text("mode") == "cover" ? max(wide, high) : min(wide, high)
            drawn = CGSize(width: natural.width * k, height: natural.height * k)
        default:
            let w = Self.length(fit?.object("w"), of: size.width, scale: scale)
            let h = Self.length(fit?.object("h"), of: size.height, scale: scale)
            switch (w, h) {
            case let (w?, h?): drawn = CGSize(width: w, height: h)
            case let (w?, nil): drawn = CGSize(width: w, height: w * natural.height / natural.width)
            case let (nil, h?): drawn = CGSize(width: h * natural.width / natural.height, height: h)
            case (nil, nil): break
            }
        }
        drawn = CGSize(width: min(max(drawn.width, 1), Self.largest), height: min(max(drawn.height, 1), Self.largest))
        // A percentage places the picture's same point on the box's (CSS's `background-position`).
        let position = layer.object("position")
        let x = Self.offset(position?.object("x"), free: size.width - drawn.width, scale: scale)
        let y = Self.offset(position?.object("y"), free: size.height - drawn.height, scale: scale)
        let repeatX = layer.object("repeat")?.flag("x") == true && drawn.width < size.width
        let repeatY = layer.object("repeat")?.flag("y") == true && drawn.height < size.height
        guard repeatX || repeatY else {
            // The picture as it is, however large it's laid: Core Animation scales the decoded picture,
            // which needs no more memory.
            let view = UIImageView(image: image)
            view.contentMode = .scaleToFill
            view.frame = CGRect(x: x, y: y, width: drawn.width, height: drawn.height)
            return (view, nil)
        }
        let tile = self.tile(image, src: src, size: drawn)
        let startX = repeatX ? x - (x / drawn.width).rounded(.up) * drawn.width : x
        let startY = repeatY ? y - (y / drawn.height).rounded(.up) * drawn.height : y
        let width = repeatX ? size.width - startX : drawn.width
        if repeatY, scrolling {
            let view = UIView(frame: CGRect(x: startX, y: 0, width: width, height: body.bounds.height + drawn.height))
            view.backgroundColor = UIColor(patternImage: tile)
            return (view, (y, drawn.height))
        }
        let view = UIView(frame: CGRect(x: startX, y: startY, width: width,
                                        height: repeatY ? size.height - startY : drawn.height))
        view.backgroundColor = UIColor(patternImage: tile)
        return (view, nil)
    }

    /// A pattern's tile: the picture drawn at `size` points, at most `tilePixels`, kept for the next layout.
    private func tile(_ image: UIImage, src: String, size: CGSize) -> UIImage {
        let key = "\(Int(size.width.rounded()))x\(Int(size.height.rounded())) \(src)"
        if let kept = tiles.first(where: { $0.key == key })?.image { return kept }
        let format = UIGraphicsImageRendererFormat.preferred()
        format.scale = min(format.scale, (Self.tilePixels / max(size.width * size.height, 1)).squareRoot())
        let made = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        tiles.append((key, made))
        if tiles.count > Self.keep { tiles.removeFirst(tiles.count - Self.keep) }
        return made
    }

    /// Where a picture starts along one side: its percentage of the room left, and its pixels.
    private static func offset(_ spec: Message?, free: CGFloat, scale: CGFloat) -> CGFloat {
        let px = spec?.number("px") ?? 0
        let pct = spec?.number("pct") ?? 0
        guard px.isFinite, pct.isFinite else { return 0 }
        return CGFloat(min(max(px, -100_000), 100_000)) * scale + CGFloat(min(max(pct, -10_000), 10_000)) / 100 * free
    }

    /**
     * A `linear-gradient()` at the page's angle (CSS's: 0 points up, turning clockwise), over the whole
     * box: its line runs through the box's centre, as long as the box is across at that angle, so the
     * first and last stops fall on its corners, as CSS has them.
     */
    private func gradient(_ layer: Message, in size: CGSize, scrolling: Bool)
        -> (view: UIView, scrolled: (start: CGPoint, end: CGPoint)?)? {
        Self.gradient(layer, in: size, window: scrolling ? body.bounds.size : nil)
    }

    /**
     * The same for any box of `size`, as the trailer's shades are drawn too (ShadeStage). Down a body
     * that scrolls, `window` is the screen's size the layer is instead, its line's ends on the document
     * given back (`scrolled`); nil for a box that holds still.
     */
    static func gradient(_ layer: Message, in size: CGSize, window scrollWindow: CGSize? = nil)
        -> (view: UIView, scrolled: (start: CGPoint, end: CGPoint)?)? {
        let scrolling = scrollWindow != nil
        let stops = layer.list("stops")
        guard stops.count >= 2, size.width > 0, size.height > 0 else { return nil }
        let angle = (layer.number("angle") ?? 180) * .pi / 180
        guard angle.isFinite else { return nil }
        let dx = CGFloat(sin(angle)), dy = CGFloat(-cos(angle))
        let length = abs(size.width * dx) + abs(size.height * dy)
        let centre = CGPoint(x: size.width / 2, y: size.height / 2)
        let start = CGPoint(x: centre.x - dx * length / 2, y: centre.y - dy * length / 2)
        let end = CGPoint(x: centre.x + dx * length / 2, y: centre.y + dy * length / 2)
        let channel = { (stop: Message, name: String) in CGFloat(min(max(stop.number(name) ?? 0, 0), 255)) / 255 }
        let colors = stops.map {
            UIColor(red: channel($0, "r"), green: channel($0, "g"), blue: channel($0, "b"),
                    alpha: CGFloat(min(max($0.number("a") ?? 1, 0), 1))).cgColor
        }
        let locations = stops.map { NSNumber(value: min(max($0.number("at") ?? 0, 0), 1)) }
        // Along an axis, a gradient layer's line in its own unit square is the box's, so its bands lie
        // across the box as CSS's do. Down a body that scrolls, it's the screen's size, its line moved
        // along the document as the page scrolls (`followScroll`), rather than a layer the document's height.
        let degrees = (layer.number("angle") ?? 180).truncatingRemainder(dividingBy: 90)
        if abs(degrees) < 0.01 || abs(abs(degrees) - 90) < 0.01 {
            let window = scrollWindow ?? size
            let view = GradientView(frame: CGRect(origin: .zero, size: window))
            let shade = view.layer as! CAGradientLayer
            shade.startPoint = CGPoint(x: start.x / window.width, y: start.y / window.height)
            shade.endPoint = CGPoint(x: end.x / window.width, y: end.y / window.height)
            shade.colors = colors
            shade.locations = locations
            return (view, scrolling ? (start, end) : nil)
        }
        // At another angle, a unit square stretched over a wide box skews the bands off square to the
        // line. A gradient straight down a box as long as the line and as wide as the box is across it,
        // turned to the angle about the box's centre (CSS's 180deg is straight down), and clipped to the
        // box, lies as CSS's does. Down a body that scrolls, the document's size, moved with the page.
        let across = abs(size.width * dy) + abs(size.height * dx)
        let holder = UIView(frame: CGRect(origin: .zero, size: size))
        holder.clipsToBounds = true
        holder.isUserInteractionEnabled = false
        let band = GradientView(frame: CGRect(x: 0, y: 0, width: across, height: length))
        band.isUserInteractionEnabled = false
        band.center = centre
        band.transform = CGAffineTransform(rotationAngle: CGFloat(angle) - .pi)
        let shade = band.layer as! CAGradientLayer
        shade.startPoint = CGPoint(x: 0.5, y: 0)
        shade.endPoint = CGPoint(x: 0.5, y: 1)
        shade.colors = colors
        shade.locations = locations
        holder.addSubview(band)
        return (holder, nil)
    }

    /// The pictures the theme's layers last asked for, which `trim` keeps.
    private var showing = Set<String>()

    /**
     * tvOS is short of memory: the decoded pictures and tiles kept for coming back to go, all but those
     * the layers shown use. Those wanted again are decoded again.
     */
    func trim() {
        decoded.removeAll { !showing.contains($0.src) }
        tiles.removeAll { tile in !showing.contains { tile.key.hasSuffix(" " + $0) } }
    }

    private func remember(_ src: String, _ image: UIImage) {
        decoded.removeAll { $0.src == src }
        decoded.append((src, image))
        if decoded.count > Self.keep { decoded.removeFirst(decoded.count - Self.keep) }
    }

    /**
     * A theme's picture, decoded off the main thread at up to the screen's width: from the web through
     * ImageFit, as the page's other pictures come, from a `data:` address the theme carries it in, or
     * from the bundled web app (`aiostv://localhost/…`). Called back on any thread.
     */
    nonisolated private static func load(_ src: String, done: @escaping (UIImage?) -> Void) {
        guard let address = URL(string: src), let scheme = address.scheme?.lowercased() else { return done(nil) }
        let decode: (Data?) -> Void = { data in done(data.flatMap { Self.picture(from: $0) }) }
        switch scheme {
        case "http", "https":
            // As it came (`width: 0`), kept in the artwork cache: shrunk here instead, so it keeps its
            // original size (`picture(from:)`).
            ImageFit.fit(address, width: 0) { data, _ in
                DispatchQueue.global(qos: .userInitiated).async { decode(data) }
            }
        case "data":
            URLSession.shared.dataTask(with: address) { data, _, _ in decode(data) }.resume()
        case WebApp.scheme:
            guard let root = WebApp.root?.standardizedFileURL else { return done(nil) }
            let file = root.appendingPathComponent(String(address.path.drop { $0 == "/" })).standardizedFileURL
            // Only inside the bundled web app.
            guard file.path.hasPrefix(root.path + "/") else { return done(nil) }
            DispatchQueue.global(qos: .userInitiated).async { decode(try? Data(contentsOf: file)) }
        default:
            done(nil)
        }
    }

    /// The most pixels a picture is decoded with: two 4K screens', about 66 MB.
    nonisolated private static let pixels = Double(3840 * 2160 * 2)

    /**
     * At up to the screen's width and `pixels` in all, decoded now, so it's drawn at once on the main
     * thread: a tall, narrow picture, within the width, could otherwise be hundreds of MB decoded.
     */
    nonisolated private static func picture(from data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let wide = properties[kCGImagePropertyPixelWidth] as? Int,
              let high = properties[kCGImagePropertyPixelHeight] as? Int, wide > 0, high > 0
        else { return nil }
        let shrink = min(Double(width) / Double(wide), (pixels / (Double(wide) * Double(high))).squareRoot(), 1)
        if shrink >= 1 { return UIImage(data: data)?.preparingForDisplay() }
        let longest = max(Int((Double(max(wide, high)) * shrink).rounded()), 1)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: longest,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        // At the scale it was shrunk by, so its size stays the original's, which CSS takes a picture's
        // own size from (`background-size: auto`).
        // By the longest sides, which a photo's EXIF rotation, applied to the thumbnail, leaves as they are.
        let scale = CGFloat(max(image.width, image.height)) / CGFloat(max(wide, high))
        return UIImage(cgImage: image, scale: scale > 0 ? scale : 1, orientation: .up)
    }
}

/// The pictures one ask has gathered, on the main thread.
private final class Batch {
    var loaded: [String: UIImage] = [:]
}

/// A view whose own layer is the gradient, so it follows the view's size.
private final class GradientView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }
}
