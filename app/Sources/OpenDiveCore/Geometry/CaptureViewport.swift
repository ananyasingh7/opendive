// ABOUTME: Chooses what region of which display is captured: the display holding the frontmost window, and on
// ABOUTME: ultrawide displays a 16:9 viewport around that window so a 1440 px frame stays legible to the model.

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
