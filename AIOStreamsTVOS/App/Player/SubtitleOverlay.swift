import AetherHost
import UIKit

/**
 * Subtitles over the video, in the page's style. AetherEngine decodes them
 * (text as styled runs, and PGS, DVB and DVD pictures) and leaves the drawing
 * to the app.
 *
 * ASS and SSA tracks go to libass (`AssRenderer`), as mpv drew them, with the
 * file's own styles. When the page forces its style on them, libass puts it on
 * their dialogue, as mpv and the Android app do, and signs keep their own.
 * Text tracks (SubRip, WebVTT and the rest) and pictures (PGS, DVB, DVD) are
 * the overlay's own drawing.
 *
 * Cues carry the source's own timestamps, so they're matched against the
 * engine's source clock, less the page's subtitle delay. The page's sizes are
 * mpv's, in units of a 720-line screen, and are scaled to the screen here, so
 * a film's shape doesn't change them; positions are still the picture's.
 */
@MainActor
final class SubtitleOverlay: UIView {
    /// The rectangle the picture fills, in this view's coordinates.
    var videoRect: @MainActor () -> CGRect = { .zero }
    /// The video's own size in its pixels, as it's stored; zero when not known.
    var videoSize: @MainActor () -> CGSize = { .zero }

    /// Seconds; positive shows them later, as mpv's `sub-delay`.
    var delay: Double = 0 {
        didSet { if delay != oldValue { refresh() } }
    }

    /**
     * How bright subtitles are drawn, 1 for full: the page's subtitle brightness over HDR video while the TV
     * shows the video in HDR (patches/web/0126, `AetherPlayer.applySubtitleBrightness`).
     * White text drawn at the SDR white tvOS maps the page's UI to can glare against a dark HDR picture.
     * Text, Blu-ray and DVD pictures and libass's drawing all dim, keeping their transparency.
     */
    var brightness: CGFloat = 1 {
        didSet {
            guard brightness != oldValue else { return }
            redraw()
            if assLoaded, let last = lastASS { showASS(last.image, rect: last.rect, scale: last.scale) }
        }
    }

    /**
     * What each colour component is multiplied by for `brightness`: the percent itself, of the gamma-encoded
     * values, as the web player scales its subtitles' colours, so a setting dims as much here as there. It
     * was once the percent of the light (the value's 2.2th root), which left 40% at two thirds of the value.
     */
    private var dimming: CGFloat { min(1, max(0, brightness)) }

    private var cues: [SubtitleCue] = []
    private var time: Double = 0
    private var look: SubtitleLook?

    /**
     * The engine's clock is read about every 0.1 s (AVPlayer's periodic observer), so on its own it draws ASS
     * animation, fades and karaoke at 10 frames a second and shows or removes each cue up to 100 ms late. Between
     * readings, while the video plays, a display link runs the time on from the last reading at the video's
     * speed, so libass is asked at the display's rate and a cue comes and goes within a frame of its time.
     * It's only a run-on: each reading takes over, a stopped clock isn't followed more than `runOnLimit`
     * past its last reading, and it rests while the video doesn't play or nothing is drawn.
     */
    private var displayLink: CADisplayLink?
    /// The last engine reading, and when it came.
    private var clockBase: (seconds: Double, at: CFTimeInterval)?
    /// Seconds of media per second of the display's time while the video plays; 0 when it doesn't.
    private var runRate: Double = 0
    private static let runOnLimit: Double = 0.3
    /// A reading this far behind where the link has run to is the same moment read a little late, not a step back.
    private static let readingJitter: Double = 0.08
    private var cropped = false
    /// What's drawn now, so a tick that changes nothing draws nothing.
    private var drawn: (ids: [Int], rect: CGRect, bounds: CGRect)?

    /// The selected track, so a switch between two with the same header still starts over.
    private var assTrackID: Int?
    /// The track's cues are raw ASS event lines (`ReadOrder,Layer,Style,...,Text`).
    private var rawASS = false
    /// The ASS track's header, which libass needs to draw it.
    private var assHeader: String?
    private lazy var ass = AssRenderer()
    private var assLoaded = false
    private let assView = UIImageView()
    /// The cues libass has had, by id, so a re-published list costs a lookup for each it has.
    private var givenIDs = Set<Int>()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        assView.isHidden = true
        addSubview(assView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a storyboard") }

    func setCues(_ cues: [SubtitleCue]) {
        self.cues = cues
        if assLoaded { giveCues() }
        refresh()
        updateLink()
    }

    /// Hands libass the cues it hasn't had, by id.
    private func giveCues() {
        var events: [SubtitleCueEvent] = []
        for cue in cues where givenIDs.insert(cue.id).inserted {
            if let event = Self.event(cue) { events.append(event) }
        }
        if !events.isEmpty { ass.add(events) }
    }

    /// A reading of the engine's clock, on the track's own time.
    func setTime(_ seconds: Double) {
        // While playing, one a little behind where the link has run to is the same moment read late.
        let behind = time - seconds
        if runRate <= 0 || behind <= 0 || behind >= Self.readingJitter { time = seconds }
        clockBase = (seconds, CACurrentMediaTime())
        refresh()
    }

    /// The video plays at `rate` seconds of media a second, or doesn't (0): the display link runs the time
    /// on between readings while it does, and rests otherwise, the time then being the last reading.
    func setPlaying(rate: Double) {
        let next = rate.isFinite ? max(0, rate) : 0
        guard next != runRate else { return }
        runRate = next
        // Starts from where the subtitles are, not from a reading made before a pause.
        if next > 0 { clockBase = (time, CACurrentMediaTime()) }
        updateLink()
    }

    /// Runs while the video plays and something is drawn: libass's track, or cues to show and remove.
    private func updateLink() {
        let wanted = runRate > 0 && window != nil && (assLoaded || !cues.isEmpty)
        guard wanted else {
            displayLink?.invalidate()
            displayLink = nil
            return
        }
        guard displayLink == nil else { return }
        let proxy = LinkProxy(self)
        let link = CADisplayLink(target: proxy, selector: #selector(LinkProxy.fire(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func runOn() {
        guard runRate > 0, let base = clockBase else { return }
        let ahead = min((CACurrentMediaTime() - base.at) * runRate, Self.runOnLimit)
        let next = base.seconds + ahead
        guard next > time else { return }
        time = next
        refresh()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateLink()
    }

    /// What the display link calls, so it doesn't hold the overlay: it ends itself once the overlay is gone.
    private final class LinkProxy: NSObject {
        weak var overlay: SubtitleOverlay?
        init(_ overlay: SubtitleOverlay) { self.overlay = overlay }

        @objc func fire(_ link: CADisplayLink) {
            MainActor.assumeIsolated {
                guard let overlay else { return link.invalidate() }
                overlay.runOn()
            }
        }
    }

    func setStyle(_ style: Style) {
        look = style.subtitles
        cropped = style.fit == .crop
        updateASS()
        redraw()
    }

    /**
     * The selected track, as far as drawing goes: `raw` when the engine hands
     * its events over as ASS event lines, and the header that styles them.
     */
    func setASSTrack(id: Int?, raw: Bool, header: String?) {
        guard id != assTrackID || raw != rawASS || header != assHeader else { return }
        assTrackID = id
        rawASS = raw
        assHeader = header
        // Another track's events and styles: start over.
        if assLoaded {
            assLoaded = false
            ass.unload()
        }
        updateASS()
        redraw()
    }

    /// The playing file's attached fonts, for libass. A new set starts the track over with them.
    func setFonts(_ fonts: [FontAttachment]) {
        guard ass.setFonts(fonts), assLoaded else { return }
        assLoaded = false
        updateASS()
        redraw()
    }

    func reset() {
        cues = []
        time = 0
        clockBase = nil
        setASSTrack(id: nil, raw: false, header: nil)
        redraw()
        updateLink()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        refresh()
    }

    /// libass draws when the track is ASS with its header, whether or not the page forces its style.
    private var libassHeader: String? {
        rawASS ? assHeader : nil
    }

    /// Loads or drops the libass track to match what should draw it.
    private func updateASS() {
        // Whether libass draws decides whether the display link has anything to do.
        defer { updateLink() }
        if let header = libassHeader {
            guard !assLoaded else { return }
            assLoaded = true
            givenIDs.removeAll()
            ass.load(header: header)
            giveCues()
        } else if assLoaded {
            assLoaded = false
            givenIDs.removeAll()
            ass.unload()
        }
        lastASS = nil
        assView.image = nil
        assView.isHidden = true
        clearText()
        drawn = nil
    }

    /// Removes the cues drawn as views, leaving libass's picture.
    private func clearText() {
        subviews.forEach { if $0 !== assView { $0.removeFromSuperview() } }
    }

    /// Draws again even if the same cues show, as after a style change.
    private func redraw() {
        drawn = nil
        refresh()
    }

    private func refresh() {
        if assLoaded {
            renderASS()
            return
        }
        let at = time - delay
        let active = cues
            .filter { $0.startTime <= at && at < $0.endTime }
            .sorted { $0.startTime < $1.startTime }
        let rect = videoRect()
        let ids = active.map(\.id)
        if let drawn, drawn.ids == ids, drawn.rect == rect, drawn.bounds == bounds { return }
        drawn = (ids, rect, bounds)
        clearText()
        guard !active.isEmpty, rect.width > 0, rect.height > 0 else { return }

        var stacks: [Int: CGFloat] = [:]
        placeImages(active.compactMap { cue -> SubtitleImage? in
            if case .image(let image) = cue.body { return image }
            return nil
        }, in: rect)
        for cue in active {
            switch cue.body {
            case .image:
                continue
            case .text(let raw):
                // An ASS track drawn in the page's style: its event lines, as plain text.
                let text = rawASS ? Self.plainText(fromASSEvents: raw) : raw
                guard !text.isEmpty else { continue }
                placeText(attributed([SubtitleRun(text: text)]), cue.placement, in: rect, stacks: &stacks)
            case .richText(let runs):
                placeText(attributed(runs.map { SubtitleRun($0) }), cue.placement, in: rect, stacks: &stacks)
            }
        }
    }

    // MARK: libass

    /**
     * libass draws over the whole view, with the picture's edges as its
     * margins, so a script's positions land on the picture and, cropped, its
     * dialogue stays on the screen. Pixels at the screen's scale, up to 2, and
     * no more than 1080p's.
     */
    private func renderASS() {
        let picture = videoRect()
        guard picture.width > 0, picture.height > 0, bounds.width > 0, bounds.height > 0 else {
            assView.isHidden = true
            return
        }
        // At most a 1080p picture, as the Android app renders: drawn larger, subtitles only cost more to
        // blend, and the screen scales the picture up.
        let fits1080p = (Self.maxPixels / Double(bounds.width * bounds.height)).squareRoot()
        let scale = min(2, max(1, traitCollection.displayScale), max(0.25, CGFloat(fits1080p)))
        func pixels(_ value: CGFloat) -> Int32 { Int32((value * scale).rounded()) }
        let video = videoSize()
        let forced = look?.forceStyle == true ? forcedStyle() : nil
        var fontScale = look?.scale ?? 1
        if forced != nil {
            // Sized to the screen rather than the picture, as the text drawing is and as the Android app does
            // (mpv's `sub-scale-with-window`): libass sizes to the picture, smaller with a film's letterbox.
            let fitted = bounds.width / picture.width * picture.height
            if picture.width >= 1, fitted > 0 { fontScale *= Double(bounds.height / min(bounds.height, fitted)) }
        } else {
            // 20% under the file's sizes, which read large on a TV, and the text's own 10% on top.
            fontScale *= 0.8 * Double(Self.textScale)
        }
        let layout = AssRenderer.Layout(
            frameWidth: pixels(bounds.width),
            frameHeight: pixels(bounds.height),
            top: pixels(picture.minY - bounds.minY),
            bottom: pixels(bounds.maxY - picture.maxY),
            left: pixels(picture.minX - bounds.minX),
            right: pixels(bounds.maxX - picture.maxX),
            // Forced, dialogue may use the whole screen, as the Android app lets it.
            useMargins: cropped || forced != nil,
            fontScale: fontScale,
            // The page's Height, and its lift above the controls while they show, as for text. libass takes
            // 0 to 100 up from the bottom; below the usual place stays at it, as libass moves only up.
            linePosition: min(100, max(0, 100 - (look?.position ?? 100))),
            videoWidth: Int32(max(0, min(16384, video.width.rounded()))),
            videoHeight: Int32(max(0, min(16384, video.height.rounded()))),
            forced: forced
        )
        let milliseconds = Int64(((time - delay) * 1000).rounded())
        ass.render(at: milliseconds, layout: layout) { [weak self] output in
            self?.show(output, scale: scale)
        }
    }

    private func show(_ output: AssRenderer.Output, scale: CGFloat) {
        guard assLoaded else { return }
        switch output {
        case .unchanged:
            break
        case .empty:
            lastASS = nil
            assView.image = nil
            assView.isHidden = true
        case .frame(let image, let rect):
            lastASS = (image, rect, scale)
            showASS(image, rect: rect, scale: scale)
        }
    }

    /// libass's last picture as it drew it, so a change of `brightness` dims it again without a new render.
    private var lastASS: (image: CGImage, rect: CGRect, scale: CGFloat)?

    private func showASS(_ image: CGImage, rect: CGRect, scale: CGFloat) {
        assView.image = UIImage(cgImage: Self.dimmed(image, by: dimming), scale: scale, orientation: .up)
        assView.frame = CGRect(
            x: bounds.minX + rect.minX / scale,
            y: bounds.minY + rect.minY / scale,
            width: rect.width / scale,
            height: rect.height / scale
        )
        assView.isHidden = false
    }

    /**
     * `image` with each colour at `factor` of its own and its transparency kept: black laid over only what
     * it draws (source-atop), which in premultiplied pixels scales the colours and leaves the alpha.
     */
    static func dimmed(_ image: CGImage, by factor: CGFloat) -> CGImage {
        guard factor < 1, image.width > 0, image.height > 0,
              let context = CGContext(
                data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: image.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) ?? CGContext(
                data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return image }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.draw(image, in: rect)
        context.setBlendMode(.sourceAtop)
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1 - max(0, factor))
        context.fill(rect)
        return context.makeImage() ?? image
    }

    /// `color` at the overlay's `brightness`, its alpha kept.
    private func dimmed(_ color: UIColor) -> UIColor {
        let factor = dimming
        guard factor < 1 else { return color }
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return color }
        return UIColor(red: red * factor, green: green * factor, blue: blue * factor, alpha: alpha)
    }

    /**
     * The page's look for libass to force on dialogue, at the sizes the text drawing uses, so a forced ASS
     * track reads as the other text subtitles do. Outside a box, ASS draws the shadow in its back colour,
     * which is the outline's here, as the Android app has it.
     */
    private func forcedStyle() -> AssRenderer.ForcedStyle {
        let look = look
        let color = Self.assColor(look?.color, default: 0xFFFF_FFFF)
        let outline = Self.assColor(look?.outlineColor, default: 0xFF00_0000)
        let boxed = look?.box == true
        return AssRenderer.ForcedStyle(
            fontName: SubtitleFonts.family(look?.font),
            bold: look?.bold == true,
            color: color,
            outlineColor: outline,
            backColor: boxed ? Self.assColor(look?.backColor, default: 0x0000_0000) : outline,
            boxed: boxed,
            fontSize: Double(Self.fontUnits),
            outline: look?.outlineSize ?? 1.65,
            shadow: look?.shadowSize ?? 0,
            margin: Double(Self.marginUnits)
        )
    }

    /// The page's `#AARRGGBB` or `#RRGGBB` (`default` as `AARRGGBB` when it doesn't read) as ASS's `RRGGBBAA`,
    /// the alpha byte as transparency.
    private static func assColor(_ text: String?, default fallback: UInt32) -> UInt32 {
        var argb = fallback
        if let text, text.hasPrefix("#"), let value = UInt32(text.dropFirst(), radix: 16) {
            argb = text.count == 7 ? 0xFF00_0000 | value : value
        }
        let alpha = argb >> 24, red = (argb >> 16) & 0xff, green = (argb >> 8) & 0xff, blue = argb & 0xff
        return red << 24 | green << 16 | blue << 8 | (255 - alpha)
    }

    /// The Android app's 1080p: what libass draws at most, in pixels.
    private static let maxPixels = 1920.0 * 1080.0

    /// An ASS cue's event lines, for libass.
    private static func event(_ cue: SubtitleCue) -> SubtitleCueEvent? {
        guard case .text(let text) = cue.body else { return nil }
        return SubtitleCueEvent(text: text, start: cue.startTime, end: cue.endTime)
    }

    /**
     * The words of ASS event lines (`ReadOrder,Layer,Style,Name,MarginL,
     * MarginR,MarginV,Effect,Text`), one line each: override blocks dropped,
     * `\N` and `\n` as line breaks, `\h` as a space. Drawings (`\p1` and up)
     * aren't words, so their lines go.
     */
    static func plainText(fromASSEvents raw: String) -> String {
        raw.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line -> String? in
            let fields = line.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
            guard fields.count == 9, Int(fields[0]) != nil else {
                return line.trimmingCharacters(in: .whitespaces)
            }
            let body = fields[8]
            if body.range(of: #"\\p[1-9]"#, options: .regularExpression) != nil { return nil }
            var text = ""
            var depth = 0
            for character in body {
                if character == "{" {
                    depth += 1
                } else if character == "}", depth > 0 {
                    depth -= 1
                } else if depth == 0 {
                    text.append(character)
                }
            }
            text = text
                .replacingOccurrences(of: "\\N", with: "\n")
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\h", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        .joined(separator: "\n")
    }

    // MARK: Pictures

    /**
     * The pictures showing now (PGS, DVB, DVD). Each is placed where the disc
     * put it (`frame`). Those in the lower half then move together, keeping
     * their spacing, so the lowest one's bottom edge sits where text
     * subtitles' does: the page's Height and lift above the controls, less
     * the margin. Discs often put them well above the bottom, a scope film's
     * especially. Ones in the upper half, such as forced ones at the top,
     * stay where the disc put them.
     */
    private func placeImages(_ images: [SubtitleImage], in rect: CGRect) {
        guard !images.isEmpty else { return }
        var placed = images.map { (image: $0, frame: frame(for: $0, in: rect)) }
        let lower = placed.indices.filter { placed[$0].frame.canvasLower }
        if let lowest = lower.map({ placed[$0].frame.rect.maxY }).max() {
            let shift = textBottom(in: rect) - lowest
            for index in lower {
                placed[index].frame.rect.origin.y += shift
            }
        }
        for (image, frame) in placed {
            let view = UIImageView(image: UIImage(cgImage: Self.dimmed(image.cgImage, by: dimming)))
            view.contentMode = .scaleToFill
            view.frame = frame.rect
            addSubview(view)
        }
    }

    /**
     * A picture's position is a fraction of the source's canvas, which is laid
     * over the picture width-aligned and centred, so a cue lands where the disc
     * put it, the black bars included. Without a canvas, it's the picture.
     * `canvasLower`: it sits in the canvas's lower half.
     */
    private func frame(for image: SubtitleImage, in rect: CGRect) -> (rect: CGRect, canvasLower: Bool) {
        var canvas = rect
        if image.canvasSize.width > 0, image.canvasSize.height > 0 {
            let scale = rect.width / image.canvasSize.width
            let height = image.canvasSize.height * scale
            canvas = CGRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height)
        }
        let placed = CGRect(
            x: canvas.minX + image.position.minX * canvas.width,
            y: canvas.minY + image.position.minY * canvas.height,
            width: image.position.width * canvas.width,
            height: image.position.height * canvas.height
        )
        let scaled = Self.scaled(placed, by: Self.pictureScale * CGFloat(look?.scale ?? 1), in: canvas)
        return (scaled, placed.midY >= canvas.midY)
    }

    /// Where the bottom line of text subtitles sits (`placeText`), for pictures to line up with.
    private func textBottom(in picture: CGRect) -> CGFloat {
        let rect = cropped ? picture.intersection(bounds) : picture
        let position = CGFloat(look?.position ?? 100) / 100
        return min(rect.maxY, picture.minY + picture.height * position) - Self.marginUnits * unit
    }

    /// Pictures at the page's Normal size: 20% under the disc's own, which reads large on a TV.
    /// The page's subtitle size (Small to Huge, also stepped from the player's controls) scales from there.
    private static let pictureScale: CGFloat = 0.8

    /**
     * A picture resized about the edge it belongs to, so it stays where the disc put it: one in the
     * canvas's lower half keeps its bottom edge, one in the upper half its top, and each keeps its
     * centre across. Kept inside the canvas when it grows.
     */
    static func scaled(_ rect: CGRect, by factor: CGFloat, in canvas: CGRect) -> CGRect {
        guard factor > 0, factor != 1 else { return rect }
        let width = rect.width * factor
        let height = rect.height * factor
        var x = rect.midX - width / 2
        var y = rect.midY >= canvas.midY ? rect.maxY - height : rect.minY
        if width <= canvas.width { x = min(max(x, canvas.minX), canvas.maxX - width) }
        if height <= canvas.height { y = min(max(y, canvas.minY), canvas.maxY - height) }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    // MARK: Text

    /// A run of text, from a plain cue or one of a styled cue's runs.
    private struct SubtitleRun {
        var text: String
        var color: SubtitleColor?
        var bold = false
        var italic = false
        var underline = false
        var strike = false

        init(text: String) {
            self.text = text
        }

        init(_ run: SubtitleTextRun) {
            text = run.text
            color = run.color
            bold = run.isBold
            italic = run.isItalic
            underline = run.isUnderlined
            strike = run.isStruckThrough
        }
    }

    /// Sizes at sub-scale 1, in units of a 720-line screen: 36 units is 5% of the screen's height,
    /// the size the page's own player draws its subtitles at (`scale * 5vh`); the text here is
    /// `textScale` of that, as it reads large on a TV. The margin is mpv's.
    private static let fontUnits: CGFloat = 36 * textScale
    /// Text subtitles, plain and ASS alike, against the page's sizes: 10% under them.
    private static let textScale: CGFloat = 0.9
    private static let marginUnits: CGFloat = 22

    /// One unit of a 720-line screen. Sized to the screen, not the picture, as mpv's `sub-scale-by-window`
    /// does, so a 2.39:1 film's letterbox doesn't make its subtitles smaller than a 16:9 episode's.
    private var unit: CGFloat { bounds.height / 720 }

    /**
     * A cue's text, drawn as two layers the way libass draws it: the outline
     * behind, and the fill on top of it. The `back` layer is the glyphs filled
     * and stroked in the outline colour; a stroke straddles the glyph edge, so
     * the fill laid over it hides the inner half and leaves the outline outside
     * the letters, at full letter width. Nil when there's no outline.
     */
    private struct CueText {
        var front: NSAttributedString
        var back: NSAttributedString?
        /// How far the outline reaches past the glyphs, and how opaque it is as a whole.
        var outlineRadius: CGFloat = 0
        var outlineAlpha: CGFloat = 1
    }

    /**
     * The outline layer: the glyphs in the outline colour, drawn again at points around a circle of the
     * outline's radius, so the outline is the glyphs grown by a disc. The text stroke UIKit offers has
     * mitred corners, which on the sharp points of letters such as A, V, W, M and K stretch into black
     * spikes ("horns"); libass joins its outlines round, and so does this. The label is larger than the
     * text by the radius on every side, so nothing is cut off at the edges.
     */
    private final class OutlineLabel: UILabel {
        var radius: CGFloat = 0

        override func drawText(in rect: CGRect) {
            guard radius > 0 else { return super.drawText(in: rect) }
            // Where the front label draws its text: the label's frame less the margin the radius added,
            // so both layers wrap at the same width and the glyphs line up.
            let text = CGRect(x: radius, y: radius,
                              width: max(0, bounds.width - 2 * radius), height: max(0, bounds.height - 2 * radius))
            let steps = min(48, max(12, Int((2 * CGFloat.pi * radius).rounded(.up))))
            for step in 0..<steps {
                let angle = 2 * CGFloat.pi * CGFloat(step) / CGFloat(steps)
                super.drawText(in: text.offsetBy(dx: cos(angle) * radius, dy: sin(angle) * radius))
            }
            super.drawText(in: text)
        }
    }

    private func attributed(_ runs: [SubtitleRun]) -> CueText {
        let look = look
        let size = max(12, Self.fontUnits * CGFloat(look?.scale ?? 1) * unit)
        let fill = dimmed(look.flatMap { Self.parseColor($0.color) } ?? .white)
        let outlineColor = dimmed(look.flatMap { Self.parseColor($0.outlineColor) } ?? .black)
        let outline = CGFloat(look?.outlineSize ?? 1.65) * unit
        let shadowSize = CGFloat(look?.shadowSize ?? 0) * unit
        let forced = look?.forceStyle == true

        var shadow: NSShadow?
        if shadowSize > 0 {
            let made = NSShadow()
            // With an outline the layer is drawn many times and made see-through as a whole (`outlineAlpha`).
            made.shadowColor = outline > 0 ? outlineColor.withAlphaComponent(1) : outlineColor
            made.shadowOffset = CGSize(width: shadowSize, height: shadowSize)
            made.shadowBlurRadius = 0
            shadow = made
        }

        let text = NSMutableAttributedString()
        let back = NSMutableAttributedString()
        for run in runs {
            var traits: UIFontDescriptor.SymbolicTraits = []
            // The page's style, when forced, decides the weight too: a cue's own bold made some tracks
            // heavier and larger-looking than the rest at the same size.
            if (run.bold && !forced) || look?.bold == true { traits.insert(.traitBold) }
            if run.italic && !forced { traits.insert(.traitItalic) }
            var font: UIFont
            if let chosen = SubtitleFonts.font(
                look?.font, size: size, bold: traits.contains(.traitBold), italic: traits.contains(.traitItalic)
            ) {
                font = chosen
            } else {
                font = UIFont.systemFont(ofSize: size, weight: traits.contains(.traitBold) ? .bold : .medium)
                if traits.contains(.traitItalic), let italic = font.fontDescriptor.withSymbolicTraits(traits) {
                    font = UIFont(descriptor: italic, size: size)
                }
            }
            // The cue's own colour, unless the page's style overrides the file's.
            var color = fill
            if !forced, let own = run.color { color = dimmed(Self.uiColor(own)) }
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color,
            ]
            if run.underline && !forced { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if run.strike && !forced { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if outline > 0 {
                // The outline layer: the glyphs in the outline colour, opaque; `OutlineLabel` draws
                // them around a circle and the label carries the colour's own alpha.
                // The shadow goes here, so it's cast by the outlined shape.
                var outlined = attributes
                outlined[.foregroundColor] = outlineColor.withAlphaComponent(1)
                if let shadow { outlined[.shadow] = shadow }
                back.append(NSAttributedString(string: run.text, attributes: outlined))
            } else if let shadow {
                attributes[.shadow] = shadow
            }
            text.append(NSAttributedString(string: run.text, attributes: attributes))
        }
        return CueText(
            front: text, back: outline > 0 ? back : nil,
            outlineRadius: outline, outlineAlpha: outlineColor.cgColor.alpha)
    }

    /**
     * Bottom-aligned cues stack upwards from the page's position, top-aligned
     * ones down from the top, as libass does. ASS placement: `\an` 7–9 top,
     * 4–6 middle, 1–3 bottom; 1, 4 and 7 left, 3, 6 and 9 right.
     */
    private func placeText(
        _ cue: CueText, _ placement: SubtitleTextPlacement?, in picture: CGRect,
        stacks: inout [Int: CGFloat]
    ) {
        let text = cue.front
        guard text.length > 0 else { return }
        // Cropped, the picture runs off the screen; the text stays on it.
        let rect = cropped ? picture.intersection(bounds) : picture
        let margin = Self.marginUnits * unit
        let alignment = placement?.alignment ?? 2
        let row = (alignment - 1) / 3  // 0 bottom, 1 middle, 2 top
        let column = (alignment - 1) % 3  // 0 left, 1 centre, 2 right

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = column == 0 ? .left : column == 2 ? .right : .center
        paragraph.lineBreakMode = .byWordWrapping
        func makeLabel<L: UILabel>(_ text: NSAttributedString, as label: L) -> L {
            let aligned = NSMutableAttributedString(attributedString: text)
            aligned.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: aligned.length))
            label.numberOfLines = 0
            label.attributedText = aligned
            return label
        }
        // Both layers hold the same glyphs in the same font, so they wrap and measure alike.
        let label = makeLabel(text, as: UILabel())
        let outlineLabel = cue.back.map { back -> OutlineLabel in
            let outline = makeLabel(back, as: OutlineLabel())
            outline.radius = cue.outlineRadius
            outline.alpha = cue.outlineAlpha
            return outline
        }
        // Wrapped lines leave this much room on both sides, so a line's background never touches the edge.
        let boxed = look?.box == true ? look.flatMap({ Self.parseColor($0.backColor) }).map { dimmed($0) } : nil
        let pad: CGFloat = boxed != nil ? Self.linePadding * Self.fontUnits * CGFloat(look?.scale ?? 1) * unit : 0
        let maxWidth = rect.width - 2 * margin - 2 * pad
        var size: CGSize
        var lines: [CGRect] = []
        if boxed != nil, let laidOut = Self.lineLayout(of: label.attributedText, maxWidth: maxWidth) {
            // The label takes the size of the layout its boxes come from, so it wraps where they do.
            size = laidOut.size
            lines = laidOut.lines
        } else {
            size = label.sizeThatFits(CGSize(width: maxWidth, height: .greatestFiniteMagnitude))
            size.width = min(size.width, maxWidth)
        }

        // The cue's place on the screen; with a background, a box behind each of its lines, as the official
        // Android app's ExoPlayer draws one (`CaptionStyleCompat`'s background colour, `SubtitlePainter`), rather
        // than one block as wide as the widest line behind them all.
        let box = UIView()
        let boxSize = CGSize(width: size.width + 2 * pad, height: size.height)
        if let boxed {
            for line in lines {
                // The label sits `pad` in, so a line's box starts at its text's own x.
                let back = UIView(frame: CGRect(
                    x: line.minX, y: line.minY, width: line.width + 2 * pad, height: line.height))
                back.backgroundColor = boxed
                back.layer.cornerRadius = Self.lineCornerRadius
                box.addSubview(back)
            }
        }

        var origin = CGPoint.zero
        switch column {
        case 0: origin.x = rect.minX + margin
        case 2: origin.x = rect.maxX - margin - boxSize.width
        default: origin.x = rect.midX - boxSize.width / 2
        }
        if let anchor = placement?.position {
            // An explicit `\pos`, as a fraction of the picture, at the point the alignment names.
            let point = CGPoint(x: picture.minX + anchor.x * picture.width, y: picture.minY + anchor.y * picture.height)
            origin.x = point.x - CGFloat(column) / 2 * boxSize.width
            origin.y = point.y - CGFloat(2 - row) / 2 * boxSize.height
        } else {
            switch row {
            case 2:
                let top = stacks[alignment] ?? rect.minY + margin
                origin.y = top
                stacks[alignment] = top + boxSize.height
            case 1:
                origin.y = rect.midY - boxSize.height / 2
            default:
                let bottom = stacks[alignment] ?? textBottom(in: picture)
                origin.y = bottom - boxSize.height
                stacks[alignment] = origin.y
            }
        }
        box.frame = CGRect(origin: origin, size: boxSize)
        let labelFrame = CGRect(x: pad, y: 0, width: size.width, height: size.height)
        if let outlineLabel {
            // Larger than the text by the outline's reach, so the outline isn't cut at the edges.
            outlineLabel.frame = labelFrame.insetBy(dx: -cue.outlineRadius, dy: -cue.outlineRadius)
            box.addSubview(outlineLabel)
        }
        label.frame = labelFrame
        box.addSubview(label)
        addSubview(box)
    }

    /// A line's background reaches past its text by this share of the font size on each side, as ExoPlayer's
    /// (`SubtitlePainter`'s `INNER_PADDING_RATIO`); above and below, the line's own height.
    private static let linePadding: CGFloat = 0.125
    /// ExoPlayer's corner radius, 2 dp.
    private static let lineCornerRadius: CGFloat = 2

    /**
     * The text's size wrapped at `maxWidth`, and where each of its lines lies at that size, both from one
     * TextKit layout. The boxes were laid out at the width the label measured for itself, which TextKit could
     * find a fraction too narrow for the widest line and wrap a word more: the boxes then stood for three lines
     * behind a label drawing two, the first one short and the last below the text. The label now takes this
     * size, with a point to spare so its own measure never wraps sooner, and the lines are laid out again at
     * that width, which wraps them as at `maxWidth` and places them as the label aligns them.
     */
    private static func lineLayout(of text: NSAttributedString?, maxWidth: CGFloat) -> (size: CGSize, lines: [CGRect])? {
        guard let text, text.length > 0, maxWidth > 0 else { return nil }
        let used = usedRect(of: text, width: maxWidth)
        let width = min(maxWidth, ceil(used.width) + 1)
        let lines = lineRects(of: text, width: width)
        let height = ceil(lines.map(\.maxY).max() ?? used.height)
        return (CGSize(width: width, height: max(height, ceil(used.height))), lines)
    }

    private static func usedRect(of text: NSAttributedString, width: CGFloat) -> CGRect {
        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.lineBreakMode = .byWordWrapping
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        return layout.usedRect(for: container)
    }

    /**
     * Where each line of `text` lies when it wraps at `width`: TextKit with the label's wrapping and no
     * padding at the container's edges. Each rect spans its line's height, so the boxes of consecutive lines
     * meet without overlapping, and its text's width, aligned as the text is.
     */
    private static func lineRects(of text: NSAttributedString, width: CGFloat) -> [CGRect] {
        guard text.length > 0 else { return [] }
        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        container.lineBreakMode = .byWordWrapping
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        var lines: [CGRect] = []
        let glyphs = layout.glyphRange(for: container)
        let string = text.string as NSString
        layout.enumerateLineFragments(forGlyphRange: glyphs) { line, _, _, range, _ in
            // A wrapped line's trailing space has no ink, so its box stops at the last word.
            let characters = layout.characterRange(forGlyphRange: range, actualGlyphRange: nil)
            var end = characters.location + characters.length
            while end > characters.location,
                  let scalar = Unicode.Scalar(string.character(at: end - 1)),
                  CharacterSet.whitespacesAndNewlines.contains(scalar) { end -= 1 }
            // A blank line has nothing to put behind.
            guard end > characters.location else { return }
            let inked = layout.glyphRange(
                forCharacterRange: NSRange(location: characters.location, length: end - characters.location),
                actualCharacterRange: nil)
            let ink = layout.boundingRect(forGlyphRange: inked, in: container)
            lines.append(CGRect(x: ink.minX, y: line.minY, width: ink.width, height: line.height))
        }
        return lines
    }

    /// `#AARRGGBB` or `#RRGGBB`, as mpv reads them.
    private static func parseColor(_ text: String) -> UIColor? {
        guard text.hasPrefix("#"), let value = UInt64(text.dropFirst(), radix: 16) else { return nil }
        let hex = text.count - 1
        let alpha = hex == 8 ? CGFloat((value >> 24) & 0xff) / 255 : 1
        return UIColor(
            red: CGFloat((value >> 16) & 0xff) / 255,
            green: CGFloat((value >> 8) & 0xff) / 255,
            blue: CGFloat(value & 0xff) / 255,
            alpha: alpha
        )
    }

    private static func uiColor(_ color: SubtitleColor) -> UIColor {
        UIColor(red: CGFloat(color.r) / 255, green: CGFloat(color.g) / 255, blue: CGFloat(color.b) / 255, alpha: 1)
    }
}
