import UIKit

/**
 * A trailer's shades, drawn by the app between the trailer and the page (patches/web/0146, the page's
 * `tvos-shades`): the gradients from the page's colour over a title page's trailer (upstream's
 * `app/item/_components/trailer.tsx`, `[data-ui=item-trailer]`) and around the home page's hero's
 * (`components/media/hero.tsx`, `[data-ui=hero-trailer]`), so the text reads over it. Drawn by WebKit,
 * a title page's two full-screen gradients took about 190 MB of the page's memory for a moment each
 * time a trailer came in (scripts/process-memory.py), whatever way they were drawn; with the page
 * already holding a 4K screen's worth, a few trailers in a row ended it. Here they're gradient
 * layers, which Core Animation draws on the GPU with no picture of their own.
 *
 * Each page's shades come apart (`owner`), as a title page's and the hero's can both be up for a
 * moment: each box where it lies, in the page's pixels, on the screen or on the page's document
 * (`scrolls`, the hero's, moved here with the page's scroll), with its `linear-gradient()`s as
 * `tvos-page-art`'s layers are (PageArtStage), and whether the trailer shows (`shown`). They fade in
 * with it and out as it goes over the page's box's own `transition-duration` (`fade`), or come and go at
 * once (`fade` 0) where the page hands the backdrop's own shades over to them as this replies that
 * they show: a title page's (patches/web/0151), whose two sets fading across each other left the text
 * over a lighter picture for a moment. The page hides its own once they're drawn (BridgeScript,
 * `data-app-shades`). A theme's shade the app can't draw
 * never comes here: the page keeps drawing its own.
 */
@MainActor
final class ShadeStage {
    let view = UIView()
    /// Tells the page its shades are drawn, so it hides its own.
    var reply: (Message) -> Void = { _ in }
    /// WebKit's scroll view for the page, whose scroll the hero's shades follow.
    weak var scrollView: UIScrollView? {
        didSet {
            scrollWatch = scrollView?.observe(\.contentOffset, options: []) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.followScroll() }
            }
        }
    }
    private var scrollWatch: NSKeyValueObservation?

    /// One page's shades: a box the screen's size, its bounds moved down the document as the page scrolls.
    private final class Shades {
        let view = UIView()
        var key: String?
        var scrolls = false
        var gradients = 0
    }
    private var owners: [Int: Shades] = [:]

    /// For the app menu's report.
    var summary: String {
        let drawn = owners.values.filter { $0.gradients > 0 }
        guard !drawn.isEmpty else { return "none" }
        let count = drawn.reduce(0) { $0 + $1.gradients }
        let shown = drawn.filter { $0.view.alpha > 0 }.count
        return "\(count) gradient" + (count == 1 ? "" : "s") + ", \(shown) of \(drawn.count) shown"
    }

    init() {
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
    }

    /// The page reloaded, or its process ended: nothing of its stays.
    func reset() {
        for shades in owners.values { shades.view.removeFromSuperview() }
        owners.removeAll()
    }

    /// The page's `tvos-shades`: one page's boxes and whether they show, or none (`boxes: null`).
    func handle(_ message: Message) {
        let id = Int(message.number("id") ?? 0)
        let owner = Int(message.number("owner") ?? 0)
        let boxes = message.list("boxes")
        guard !boxes.isEmpty else {
            owners.removeValue(forKey: owner)?.view.removeFromSuperview()
            reply(["type": "tvos-shades", "owner": owner, "id": id, "drawn": false])
            return
        }
        let shades: Shades
        if let known = owners[owner] {
            shades = known
        } else {
            shades = Shades()
            shades.view.frame = view.bounds
            shades.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            shades.view.isUserInteractionEnabled = false
            shades.view.clipsToBounds = true
            shades.view.alpha = 0
            view.addSubview(shades.view)
            owners[owner] = shades
        }
        var scale: CGFloat = 1
        if let pageWidth = message.number("pageWidth"), pageWidth.isFinite, pageWidth > 0, view.bounds.width > 0 {
            scale = view.bounds.width / CGFloat(pageWidth)
        }
        var unchanged = message
        unchanged.removeValue(forKey: "id")
        unchanged.removeValue(forKey: "shown")
        let key = JSON.key(unchanged)
        if key == nil || key != shades.key {
            shades.view.subviews.forEach { $0.removeFromSuperview() }
            shades.scrolls = message.flag("scrolls") == true
            var drawn = 0
            var missing = 0
            for box in boxes.prefix(8) {
                func number(_ name: String) -> CGFloat {
                    guard let value = box.number(name), value.isFinite else { return 0 }
                    return CGFloat(min(max(value, -100_000), 100_000)) * scale
                }
                let frame = CGRect(x: number("x"), y: number("y"),
                                   width: max(0, number("width")), height: max(0, number("height")))
                guard frame.width > 0, frame.height > 0 else { continue }
                let holder = UIView(frame: frame)
                holder.isUserInteractionEnabled = false
                holder.clipsToBounds = true
                let opacity = box.number("opacity") ?? 1
                holder.alpha = CGFloat(opacity.isFinite ? min(max(opacity, 0), 1) : 1)
                // Bottom first, as the page's CSS lists them top first.
                for layer in box.list("layers").prefix(8).reversed() {
                    guard layer.text("kind") == "linear",
                          let laid = PageArtStage.gradient(layer, in: frame.size) else {
                        missing += 1
                        continue
                    }
                    holder.addSubview(laid.view)
                    drawn += 1
                }
                shades.view.addSubview(holder)
            }
            // All or none: a shade left out would leave the page's hidden with nothing in its place.
            if missing > 0 { shades.view.subviews.forEach { $0.removeFromSuperview() } }
            shades.gradients = missing == 0 ? drawn : 0
            shades.key = shades.gradients > 0 ? key : nil
            followScroll(placing: true)
        }
        let seconds = message.number("fade") ?? 0
        show(shades, (message.number("shown") ?? 0) > 0 && shades.gradients > 0,
             over: seconds.isFinite ? min(max(seconds, 0), 3) : 0)
        reply(["type": "tvos-shades", "owner": owner, "id": id, "drawn": shades.gradients > 0])
    }

    /// Faded in with the trailer and out as it goes, as the page's box is.
    private func show(_ shades: Shades, _ on: Bool, over seconds: TimeInterval) {
        let alpha: CGFloat = on ? 1 : 0
        guard shades.view.alpha != alpha else { return }
        UIView.animate(withDuration: seconds, delay: 0,
                       options: [.curveEaseInOut, .beginFromCurrentState]) { [view = shades.view] in
            view.alpha = alpha
        }
    }

    /// The hero's shades, on the page's document, moved with its scroll.
    private func followScroll(placing: Bool = false) {
        guard let scrollView else { return }
        let y = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for shades in owners.values {
            let top: CGFloat = shades.scrolls ? y : 0
            if placing || shades.view.bounds.origin.y != top { shades.view.bounds.origin.y = top }
        }
        CATransaction.commit()
    }
}
