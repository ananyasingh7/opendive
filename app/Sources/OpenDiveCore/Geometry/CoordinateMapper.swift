// ABOUTME: Converts between the normalized 0..1000 model coordinate space and global display points.
// ABOUTME: Uses Quartz global coordinates (top-left origin), matching CGEvent, CGDisplayBounds, AXPosition and CGWindowList.

import CoreGraphics
import Foundation

public struct CoordinateMapper: Equatable, Sendable {
    public static let normalizedMax: Double = 1000

    /// The captured region's bounds in Quartz global points (may have negative origin on multi-monitor setups).
    /// Normally the whole display; on ultrawide displays a focus viewport inside it (see `CaptureViewport`).
    /// The model's 0..1000 coordinates are relative to this rect, exactly matching the pixels it was sent.
    public let displayBounds: CGRect
    /// The surface overlay views draw on (the whole display). `localPoint`/`localRect` are relative to its origin.
    public let surfaceBounds: CGRect

    public init(displayBounds: CGRect, surfaceBounds: CGRect? = nil) {
        self.displayBounds = displayBounds
        self.surfaceBounds = surfaceBounds ?? displayBounds
    }

    /// Offset of the captured region inside the overlay surface.
    private var surfaceOffset: CGPoint {
        CGPoint(x: displayBounds.minX - surfaceBounds.minX, y: displayBounds.minY - surfaceBounds.minY)
    }

    // MARK: Normalized → global

    /// Maps a normalized point to a global Quartz point. Inputs are clamped to 0..1000.
    public func globalPoint(nx: Double, ny: Double) -> CGPoint {
        let cx = Self.clamp(nx) / Self.normalizedMax
        let cy = Self.clamp(ny) / Self.normalizedMax
        // Keep the point strictly inside the display so x=1000 never lands on a neighbouring monitor.
        let maxX = displayBounds.maxX - 1
        let maxY = displayBounds.maxY - 1
        let x = min(displayBounds.minX + cx * displayBounds.width, maxX)
        let y = min(displayBounds.minY + cy * displayBounds.height, maxY)
        return CGPoint(x: x, y: y)
    }

    /// Maps a normalized point to surface-local points (origin at the display's top-left), for overlay drawing.
    public func localPoint(nx: Double, ny: Double) -> CGPoint {
        CGPoint(
            x: surfaceOffset.x + Self.clamp(nx) / Self.normalizedMax * displayBounds.width,
            y: surfaceOffset.y + Self.clamp(ny) / Self.normalizedMax * displayBounds.height
        )
    }

    /// Maps a global Quartz point to surface-local points (overlay drawing of real cursor/click positions).
    public func surfaceLocal(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x - surfaceBounds.minX, y: point.y - surfaceBounds.minY)
    }

    /// Maps normalized `[x1, y1, x2, y2]` to a display-local rect (corners are re-ordered if inverted).
    public func localRect(_ bounds: [Double]) -> CGRect? {
        guard bounds.count == 4 else { return nil }
        let a = localPoint(nx: bounds[0], ny: bounds[1])
        let b = localPoint(nx: bounds[2], ny: bounds[3])
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }

    // MARK: Global → normalized

    /// Maps a global point to integer normalized coordinates, clamped to 0..1000.
    public func normalized(_ point: CGPoint) -> (x: Int, y: Int) {
        guard displayBounds.width > 0, displayBounds.height > 0 else { return (0, 0) }
        let nx = (point.x - displayBounds.minX) / displayBounds.width * Self.normalizedMax
        let ny = (point.y - displayBounds.minY) / displayBounds.height * Self.normalizedMax
        return (Int(Self.clamp(nx).rounded()), Int(Self.clamp(ny).rounded()))
    }

    /// Maps a global rect to normalized `[x1, y1, x2, y2]`, clipped to the display. Nil if fully off-display.
    public func normalizedBounds(_ rect: CGRect) -> [Int]? {
        let clipped = rect.standardized.intersection(displayBounds)
        guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else { return nil }
        let tl = normalized(CGPoint(x: clipped.minX, y: clipped.minY))
        let br = normalized(CGPoint(x: clipped.maxX, y: clipped.maxY))
        return [tl.x, tl.y, br.x, br.y]
    }

    public func contains(_ point: CGPoint) -> Bool {
        displayBounds.contains(point)
    }

    public static func clamp(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), normalizedMax)
    }
}

/// Converts a rect between Quartz global (top-left origin) and Cocoa global (bottom-left origin) spaces.
public enum ScreenSpace {
    /// `primaryHeight` is the height of the primary (menu-bar) screen, whose origin anchors both spaces.
    public static func cocoaRect(fromQuartz rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    public static func quartzRect(fromCocoa rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    public static func quartzPoint(fromCocoa point: CGPoint, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: primaryHeight - point.y)
    }
}
