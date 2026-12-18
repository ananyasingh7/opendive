// ABOUTME: Chooses what region of which display is captured: the display holding the frontmost window, and on
// ABOUTME: ultrawide displays a viewport around that window (full-height 16:9, or a tight crop) so frames stay legible.

import CoreGraphics
import Foundation

public enum CaptureViewport {
    /// Displays wider than this (e.g. 32:9 = 3.56) get a focus viewport instead of a full-display frame.
    public static let ultrawideAspect: CGFloat = 2.1
    public static let viewportAspect: CGFloat = 16.0 / 9.0
    /// Horizontal breathing room kept around a focus window that is wider than the default viewport.
    public static let margin: CGFloat = 40

    /// Windows closer than this to the anchor (popovers, sheets, palettes) are kept in view with it.
    public static let attachedReach: CGFloat = 240

    /// How an ultrawide viewport is sized around the focus window.
    public enum Framing: Sendable, Equatable {
        /// Full display height, 16:9 (or wider for a wide window). The original behaviour.
        case fullHeight
        /// Cropped to the focus window + `tightMargin`, at least `tightMinSize`, aspect within `tightAspect`.
        /// Forensics A6: Freeform (1000×700) filled only 41%×49% of a 2560×1440 viewport → 2.5 pt per frame pixel at
        /// max_edge 1024, so 1 px strokes and small swatches vanished. Tight: ~1.05 pt/px.
        case tight
    }

    public static let tightMargin: CGFloat = 32
    /// Small windows still get some surrounding context (and a legible, not absurdly zoomed, frame).
    public static let tightMinSize = CGSize(width: 960, height: 600)
    /// Width / height bounds of a tight viewport (portrait-ish 3:4 … 16:9).
    public static let tightAspect: ClosedRange<CGFloat> = 0.75...(16.0 / 9.0)
    /// A previous tight viewport that still holds the focus is kept while its area is at most this × the ideal one,
    /// so popovers opening/closing or small window nudges never re-zoom the model's view.
    public static let tightStickiness: CGFloat = 1.6

    /// The capture region for `display` with the chosen `framing` (see the `.fullHeight` overload for its rules).
    public static func region(display: CGRect, anchor: CGRect?, attached: [CGRect], previous: CGRect?,
                              framing: Framing) -> CGRect {
        switch framing {
        case .fullHeight: return region(display: display, anchor: anchor, attached: attached, previous: previous)
        case .tight: return tightRegion(display: display, anchor: anchor, attached: attached, previous: previous)
        }
    }

    /// The capture region (Quartz global) for `display`, anchored on a single window (see the anchored overload).
    public static func region(display: CGRect, focusWindow: CGRect?, previous: CGRect?) -> CGRect {
        region(display: display, anchor: focusWindow, attached: [], previous: previous)
    }

    /// The capture region (Quartz global) for `display`. Full display unless ultrawide; then a full-height viewport
    /// around the frontmost app's main window (`anchor`) plus any popover/sheet next to it (`attached`), clamped to
    /// the display. Live test 18:17: a 323×570 Calendar popover used to recentre the viewport by 556 px onto Rex.
    /// Rules, in order:
    /// 1. If `previous` already contains anchor + attached, it is kept (no pan at all).
    /// 2. If `previous` overlaps the anchor, it pans by the minimum needed to include them (anchor first).
    /// 3. Otherwise the viewport is centred on anchor + attached (or on the anchor when they do not fit together).
    public static func region(display: CGRect, anchor: CGRect?, attached: [CGRect], previous: CGRect?) -> CGRect {
        guard display.width > 0, display.height > 0, display.width / display.height > ultrawideAspect else { return display }
        let validPrevious = previous.flatMap { display.contains($0) ? $0 : nil }
        let clippedAnchor = anchor.map { $0.standardized.intersection(display) }
        guard let main = clippedAnchor, !main.isNull, main.width > 1, main.height > 1 else {
            return validPrevious ?? display
        }
        let focus = attached.reduce(main) { union, window in
            let clipped = window.standardized.intersection(display)
            return clipped.isNull || clipped.width <= 1 || clipped.height <= 1 ? union : union.union(clipped)
        }
        if let validPrevious, validPrevious.contains(focus) { return validPrevious }

        let width = min(display.width, max((display.height * viewportAspect).rounded(.down), main.width + 2 * margin))
        // Keep popovers in view only if they fit alongside the main window; the main window always wins.
        let target = focus.width + 2 * margin <= width ? focus : main
        var x: CGFloat
        if let validPrevious, validPrevious.width == width, validPrevious.intersects(main) {
            x = validPrevious.minX
            if target.maxX > x + width { x = target.maxX + min(margin, width - target.width) - width }
            if target.minX < x { x = target.minX - min(margin, width - target.width) }
        } else {
            x = (target.midX - width / 2).rounded()
        }
        x = min(max(x.rounded(), display.minX), display.maxX - width)
        return CGRect(x: x, y: display.minY, width: width, height: display.height)
    }

    /// Tight framing on ultrawides (non-ultrawide displays are still captured whole). Rules, in order:
    /// 1. No usable anchor: keep `previous` (if on the display) or the whole display.
    /// 2. Attached windows are included when anchor + attached fit on the display; else the anchor alone.
    /// 3. `previous` is kept if it contains the target and is at most `tightStickiness` × the ideal area.
    /// 4. `previous` of exactly the ideal size that overlaps the anchor pans minimally to include the target.
    /// 5. Otherwise the ideal-size viewport is centred on the target. Always clamped inside the display.
    static func tightRegion(display: CGRect, anchor: CGRect?, attached: [CGRect], previous: CGRect?) -> CGRect {
        guard display.width > 0, display.height > 0, display.width / display.height > ultrawideAspect else { return display }
        let validPrevious = previous.flatMap { display.contains($0) ? $0 : nil }
        let clippedAnchor = anchor.map { $0.standardized.intersection(display) }
        guard let main = clippedAnchor, !main.isNull, main.width > 1, main.height > 1 else {
            return validPrevious ?? display
        }
        let focus = attached.reduce(main) { union, window in
            let clipped = window.standardized.intersection(display)
            return clipped.isNull || clipped.width <= 1 || clipped.height <= 1 ? union : union.union(clipped)
        }
        let focusSize = tightSize(for: focus, display: display)
        let fits = focus.width + 2 * tightMargin <= display.width && focus.height + 2 * tightMargin <= display.height
        let target = fits ? focus : main
        let size = fits ? focusSize : tightSize(for: main, display: display)

        if let p = validPrevious, p.contains(target), p.width >= size.width, p.height >= size.height,
           p.width * p.height <= size.width * size.height * tightStickiness {
            return p
        }
        var origin: CGPoint
        if let p = validPrevious, p.size == size, p.intersects(main) {
            origin = p.origin
            let mx = min(tightMargin, max(0, (size.width - target.width) / 2))
            let my = min(tightMargin, max(0, (size.height - target.height) / 2))
            if target.maxX + mx > origin.x + size.width { origin.x = target.maxX + mx - size.width }
            if target.minX - mx < origin.x { origin.x = target.minX - mx }
            if target.maxY + my > origin.y + size.height { origin.y = target.maxY + my - size.height }
            if target.minY - my < origin.y { origin.y = target.minY - my }
        } else {
            origin = CGPoint(x: target.midX - size.width / 2, y: target.midY - size.height / 2)
        }
        let x = min(max(origin.x.rounded(), display.minX), display.maxX - size.width)
        let y = min(max(origin.y.rounded(), display.minY), display.maxY - size.height)
        return CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    /// Ideal tight viewport size for `focus`: + margin, ≥ min size, aspect within bounds, ≤ display.
    static func tightSize(for focus: CGRect, display: CGRect) -> CGSize {
        var w = max(focus.width + 2 * tightMargin, tightMinSize.width)
        var h = max(focus.height + 2 * tightMargin, tightMinSize.height)
        if w / h > tightAspect.upperBound { h = w / tightAspect.upperBound }
        if w / h < tightAspect.lowerBound { w = h * tightAspect.lowerBound }
        return CGSize(width: min(w, display.width).rounded(.up), height: min(h, display.height).rounded(.up))
    }

    /// Splits the frontmost app's on-screen windows (front-to-back Quartz rects) into the main window to anchor on
    /// (the largest standard-sized window on the display of its frontmost window) and the small windows attached to it
    /// (popovers, sheets) that should stay in view. Nil when the app has no standard-sized window.
    public static func anchorWindows(_ windows: [CGRect], displays: [CGRect]) -> (anchor: CGRect, attached: [CGRect])? {
        let standard = windows.filter { $0.width >= 120 && $0.height >= 80 }
        guard let first = standard.first else { return nil }
        let display = bestDisplayIndex(for: first, displays: displays)
        let sameDisplay = { (rect: CGRect) in display == nil || bestDisplayIndex(for: rect, displays: displays) == display }
        let anchor = standard.filter(sameDisplay).max { $0.width * $0.height < $1.width * $1.height } ?? first
        let reach = anchor.insetBy(dx: -attachedReach, dy: -attachedReach)
        let attached = windows.filter { $0 != anchor && $0.width >= 20 && $0.height >= 20 && sameDisplay($0) && reach.intersects($0) }
        return (anchor, attached)
    }

    /// The display (by index into `displays`) sharing the largest area with `window`; nil if it is on none.
    public static func bestDisplayIndex(for window: CGRect, displays: [CGRect]) -> Int? {
        var best: (index: Int, area: CGFloat)?
        for (index, bounds) in displays.enumerated() {
            let overlap = window.standardized.intersection(bounds)
            guard !overlap.isNull else { continue }
            let area = overlap.width * overlap.height
            if area > 0, area > (best?.area ?? 0) { best = (index, area) }
        }
        return best?.index
    }

    /// The same crop in Core Image space (bottom-left origin) for a source image `pixelHeight` tall.
    public static func bottomLeftCrop(_ topLeftCrop: CGRect, pixelHeight: CGFloat) -> CGRect {
        CGRect(x: topLeftCrop.minX, y: pixelHeight - topLeftCrop.maxY, width: topLeftCrop.width, height: topLeftCrop.height)
    }

    /// Pixel crop (top-left origin) of `region` inside a frame captured from `display` at `pixelSize`.
    public static func pixelCrop(region: CGRect, display: CGRect, pixelSize: CGSize) -> CGRect {
        guard display.width > 0, display.height > 0 else { return CGRect(origin: .zero, size: pixelSize) }
        let sx = pixelSize.width / display.width
        let sy = pixelSize.height / display.height
        let crop = CGRect(x: ((region.minX - display.minX) * sx).rounded(), y: ((region.minY - display.minY) * sy).rounded(),
                          width: (region.width * sx).rounded(), height: (region.height * sy).rounded())
        return crop.intersection(CGRect(origin: .zero, size: pixelSize))
    }
}
