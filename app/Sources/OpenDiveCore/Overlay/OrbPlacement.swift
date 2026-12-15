// ABOUTME: Pure geometry + persistence for the floating orb: the orb's center is moved ONLY by a user drag (or clamped when
// ABOUTME: its display is gone); captions and the control popover are laid out around it and can never shift it.

import CoreGraphics
import Foundation

/// One connected display in Cocoa global coordinates (y up). `key` is a stable per-display identifier (CoreGraphics UUID).
public struct OrbScreen: Equatable, Sendable {
    public var key: String
    public var frame: CGRect
    public var visibleFrame: CGRect

    public init(key: String, frame: CGRect, visibleFrame: CGRect) {
        self.key = key
        self.frame = frame
        self.visibleFrame = visibleFrame
    }
}

/// Where the user put the orb on one display: global center plus the position relative to that display, so a changed
/// display arrangement maps the orb back to the same spot on the same monitor.
public struct OrbAnchor: Codable, Equatable, Sendable {
    public var centerX: Double
    public var centerY: Double
    /// 0..1 inside the display frame.
    public var relativeX: Double
    public var relativeY: Double

    public init(center: CGPoint, on screen: OrbScreen) {
        centerX = Double(center.x)
        centerY = Double(center.y)
        let f = screen.frame
        relativeX = f.width > 0 ? Double((center.x - f.minX) / f.width) : 0.5
        relativeY = f.height > 0 ? Double((center.y - f.minY) / f.height) : 0.5
    }

    public var center: CGPoint { CGPoint(x: centerX, y: centerY) }
}

/// Per-display anchors plus the display the user last dropped the orb on.
public struct OrbAnchorBook: Codable, Equatable, Sendable {
    public var lastDisplayKey: String?
    public var anchors: [String: OrbAnchor] = [:]

    public init() {}

    /// The user finished a drag: remember the spot for that display and make it the preferred one.
    public mutating func record(center: CGPoint, screens: [OrbScreen]) {
        guard let screen = OrbGeometry.screen(containing: center, in: screens) ?? OrbGeometry.nearestScreen(to: center, in: screens)
        else { return }
        anchors[screen.key] = OrbAnchor(center: center, on: screen)
        lastDisplayKey = screen.key
    }
}

/// UserDefaults persistence (one JSON blob). Injectable defaults keep tests off the user's real preferences.
public struct OrbAnchorStore {
    public static let key = "orb.anchors.v1"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> OrbAnchorBook {
        guard let data = defaults.data(forKey: Self.key),
              let book = try? JSONDecoder().decode(OrbAnchorBook.self, from: data) else { return OrbAnchorBook() }
        return book
    }

    public func save(_ book: OrbAnchorBook) {
        if let data = try? JSONEncoder().encode(book) { defaults.set(data, forKey: Self.key) }
    }

    public func reset() {
        defaults.removeObject(forKey: Self.key)
    }
}

/// Which side of the orb a popover / caption sits on.
public enum OrbEdge: String, Equatable, Sendable {
    case above, below, left, right
}

public struct OrbLayout: Equatable, Sendable {
    /// The orb panel. Depends only on the center: identical for every caption / popover combination.
    public var orbFrame: CGRect
    public var captionFrame: CGRect?
    public var popoverFrame: CGRect?
    public var popoverEdge: OrbEdge?
    public var captionEdge: OrbEdge?
}

public enum OrbGeometry {
    /// Visible sphere diameter.
    public static let orbDiameter: CGFloat = 72
    /// Panel holding the orb plus room for its glow. Fixed: the orb window never resizes.
    public static let panelSide: CGFloat = 108
    /// Space between the sphere's edge and an attached caption / popover.
    public static let gap: CGFloat = 8
    /// Distance kept from the visible-frame edge when a lost orb has to be pulled back on screen.
    public static let clampMargin: CGFloat = 6

    public static var orbRadius: CGFloat { orbDiameter / 2 }

    public static func orbFrame(center: CGPoint) -> CGRect {
        CGRect(x: center.x - panelSide / 2, y: center.y - panelSide / 2, width: panelSide, height: panelSide)
    }

    public static func screen(containing point: CGPoint, in screens: [OrbScreen]) -> OrbScreen? {
        screens.first { $0.frame.contains(point) }
    }

    public static func nearestScreen(to point: CGPoint, in screens: [OrbScreen]) -> OrbScreen? {
        screens.min { distance(point, $0.frame) < distance(point, $1.frame) }
    }

    /// Default spot on a display: bottom-center, above the Dock.
    public static func defaultCenter(on screen: OrbScreen) -> CGPoint {
        CGPoint(x: screen.visibleFrame.midX, y: screen.visibleFrame.minY + orbRadius + 28)
    }

    /// Pulls a center into `visible` so the whole sphere can be seen and grabbed.
    public static func clamp(_ center: CGPoint, into visible: CGRect) -> CGPoint {
        let inset = orbRadius + clampMargin
        let box = visible.insetBy(dx: min(inset, visible.width / 2), dy: min(inset, visible.height / 2))
        return CGPoint(x: min(max(center.x, box.minX), box.maxX), y: min(max(center.y, box.minY), box.maxY))
    }

    /// Where the orb goes at launch or after a display change. The saved center is used *exactly* whenever it is still on
    /// a connected display; it is only clamped when its display disappeared or the point is off every screen.
    public static func resolveCenter(book: OrbAnchorBook, screens: [OrbScreen], defaultScreen: OrbScreen?) -> CGPoint {
        guard let fallbackScreen = defaultScreen ?? screens.first else { return .zero }
        // Preferred display first, then any other connected display the user placed the orb on before.
        var candidates: [String] = []
        if let last = book.lastDisplayKey { candidates.append(last) }
        candidates += book.anchors.keys.sorted().filter { $0 != book.lastDisplayKey }
        for key in candidates {
            guard let anchor = book.anchors[key], let screen = screens.first(where: { $0.key == key }) else { continue }
            if screen.frame.contains(anchor.center) { return anchor.center }
            // Same monitor, new arrangement / resolution: same relative spot on it.
            let mapped = CGPoint(x: screen.frame.minX + CGFloat(anchor.relativeX) * screen.frame.width,
                                 y: screen.frame.minY + CGFloat(anchor.relativeY) * screen.frame.height)
            return screen.frame.contains(mapped) ? mapped : clamp(mapped, into: screen.visibleFrame)
        }
        // Saved display(s) disconnected: keep the global point if it happens to be on another screen, else clamp.
        if let last = book.lastDisplayKey, let anchor = book.anchors[last] {
            if screen(containing: anchor.center, in: screens) != nil { return anchor.center }
            if let near = nearestScreen(to: anchor.center, in: screens) { return clamp(anchor.center, into: near.visibleFrame) }
        }
        return defaultCenter(on: fallbackScreen)
    }

    /// Runtime screen change (display unplugged, resolution change). Returns nil when the orb must stay where it is.
    public static func relocationIfOffScreen(center: CGPoint, book: OrbAnchorBook, screens: [OrbScreen],
                                             defaultScreen: OrbScreen?) -> CGPoint? {
        if screen(containing: center, in: screens) != nil {
            // Still visible. Only move if the user's preferred display came back and the orb was displaced from it.
            guard let last = book.lastDisplayKey, let anchor = book.anchors[last],
                  screens.contains(where: { $0.key == last }), anchor.center != center else { return nil }
            let preferred = resolveCenter(book: book, screens: screens, defaultScreen: defaultScreen)
            let displacedFromPreferred = screens.first(where: { $0.key == last }).map { !$0.frame.contains(center) } ?? false
            return displacedFromPreferred ? preferred : nil
        }
        return resolveCenter(book: book, screens: screens, defaultScreen: defaultScreen)
    }

    /// Frames for the orb and its attachments. The orb frame is a pure function of `center`.
    public static func layout(center: CGPoint, caption: CGSize?, popover: CGSize?, screens: [OrbScreen]) -> OrbLayout {
        let orb = orbFrame(center: center)
        let visible = (screen(containing: center, in: screens) ?? nearestScreen(to: center, in: screens))?.visibleFrame
            ?? CGRect(x: center.x - 2000, y: center.y - 2000, width: 4000, height: 4000)
        let disc = CGRect(x: center.x - orbRadius, y: center.y - orbRadius, width: orbDiameter, height: orbDiameter)

        var result = OrbLayout(orbFrame: orb)
        if let popover {
            let (frame, edge) = place(popover, around: disc, in: visible, order: [.above, .below, .right, .left])
            result.popoverFrame = frame
            result.popoverEdge = edge
        }
        if let caption {
            // Captions stay above/below; with a popover open they take the opposite vertical side.
            var order: [OrbEdge] = [.above, .below]
            if result.popoverEdge == .above { order = [.below, .above] }
            var (frame, edge) = place(caption, around: disc, in: visible, order: order)
            if let popoverFrame = result.popoverFrame, frame.intersects(popoverFrame) {
                // No room on the free side (orb in a corner): stack the caption beyond the popover instead.
                switch edge {
                case .above: frame.origin.y = popoverFrame.maxY + gap
                case .below: frame.origin.y = popoverFrame.minY - gap - frame.height
                case .left, .right: break
                }
            }
            result.captionFrame = frame
            result.captionEdge = edge
        }
        return result
    }

    /// First edge in `order` where `size` fits fully inside `visible`; otherwise the roomiest one. Slides along the edge
    /// to stay on screen. Never overlaps the sphere.
    static func place(_ size: CGSize, around disc: CGRect, in visible: CGRect, order: [OrbEdge]) -> (CGRect, OrbEdge) {
        func frame(_ edge: OrbEdge) -> CGRect {
            switch edge {
            case .above: return CGRect(x: disc.midX - size.width / 2, y: disc.maxY + gap, width: size.width, height: size.height)
            case .below: return CGRect(x: disc.midX - size.width / 2, y: disc.minY - gap - size.height, width: size.width, height: size.height)
            case .right: return CGRect(x: disc.maxX + gap, y: disc.midY - size.height / 2, width: size.width, height: size.height)
            case .left: return CGRect(x: disc.minX - gap - size.width, y: disc.midY - size.height / 2, width: size.width, height: size.height)
            }
        }
        func room(_ edge: OrbEdge) -> CGFloat {
            switch edge {
            case .above: return visible.maxY - disc.maxY - gap - size.height
            case .below: return disc.minY - gap - size.height - visible.minY
            case .right: return visible.maxX - disc.maxX - gap - size.width
            case .left: return disc.minX - gap - size.width - visible.minX
            }
        }
        let edge = order.first { edge in
            let f = slide(frame(edge), edge: edge, in: visible)
            return room(edge) >= 0 && visible.contains(f)
        } ?? order.max { room($0) < room($1) } ?? .above
        return (slide(frame(edge), edge: edge, in: visible), edge)
    }

    /// Keeps the cross-axis inside the screen (e.g. a popover above an orb in the corner shifts sideways).
    private static func slide(_ rect: CGRect, edge: OrbEdge, in visible: CGRect) -> CGRect {
        var r = rect
        switch edge {
        case .above, .below:
            r.origin.x = min(max(r.minX, visible.minX), max(visible.minX, visible.maxX - r.width))
        case .left, .right:
            r.origin.y = min(max(r.minY, visible.minY), max(visible.minY, visible.maxY - r.height))
        }
        return r
    }

    private static func distance(_ p: CGPoint, _ r: CGRect) -> CGFloat {
        let dx = max(r.minX - p.x, 0, p.x - r.maxX)
        let dy = max(r.minY - p.y, 0, p.y - r.maxY)
        return (dx * dx + dy * dy).squareRoot()
    }
}
