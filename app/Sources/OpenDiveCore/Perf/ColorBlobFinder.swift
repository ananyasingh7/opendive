// ABOUTME: Finds the centroid/bounding box of pixels matching a target colour in a BGRA buffer (strided scan inside an ROI).
// ABOUTME: Arena detector for `--perf-bench` and the seed of the reactive engine's `color_blob` mode.

import CoreGraphics
import Foundation

public struct ColorBlob: Equatable, Sendable {
    /// Centroid and bounds in buffer pixels (top-left origin).
    public let centroid: CGPoint
    public let bounds: CGRect
    public let matchedSamples: Int
}

public struct BGRAColor: Equatable, Sendable {
    public let r: UInt8, g: UInt8, b: UInt8
    public init(r: UInt8, g: UInt8, b: UInt8) {
        self.r = r
        self.g = g
        self.b = b
    }
}

public enum ColorBlobFinder {
    /// - Parameters:
    ///   - roi: Pixel rect to search (clipped to the buffer); nil = whole buffer.
    ///   - stride: Sample every `stride` pixels in x and y (2 ⇒ 4× fewer reads; targets ≥ 2·stride px are still found).
    ///   - tolerance: Max per-channel absolute difference.
    ///   - minSamples: Matches below this are treated as noise.
    public static func find(
        base: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int,
        color: BGRAColor, tolerance: Int = 24, roi: CGRect? = nil, stride: Int = 2, minSamples: Int = 2
    ) -> ColorBlob? {
        let full = CGRect(x: 0, y: 0, width: width, height: height)
        let area = (roi ?? full).intersection(full).integral
        guard !area.isNull, area.width >= 1, area.height >= 1 else { return nil }
        let step = max(1, stride)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var count = 0, sumX = 0, sumY = 0
        var minX = Int.max, minY = Int.max, maxX = Int.min, maxY = Int.min
        // |v - t| <= tol  ⇔  lo <= v <= hi  ⇔  UInt(v - lo) <= hi - lo (one unsigned compare per channel, no abs).
        let tol = max(0, tolerance)
        func range(_ t: UInt8) -> (lo: Int, span: UInt) {
            let lo = max(0, Int(t) - tol)
            return (lo, UInt(min(255, Int(t) + tol) - lo))
        }
        let r = range(color.r), g = range(color.g), b = range(color.b)
        let maxXEnd = Int(area.maxX), maxYEnd = Int(area.maxY)
        var y = Int(area.minY)
        while y < maxYEnd {
            let row = bytes + y * bytesPerRow
            var x = Int(area.minX)
            while x < maxXEnd {
                let p = row + x * 4
                if UInt(bitPattern: Int(p[2]) - r.lo) <= r.span, UInt(bitPattern: Int(p[1]) - g.lo) <= g.span,
                   UInt(bitPattern: Int(p[0]) - b.lo) <= b.span {
                    count += 1
                    sumX += x
                    sumY += y
                    minX = min(minX, x); maxX = max(maxX, x)
                    minY = min(minY, y); maxY = max(maxY, y)
                }
                x += step
            }
            y += step
        }
        guard count >= minSamples else { return nil }
        return ColorBlob(centroid: CGPoint(x: Double(sumX) / Double(count) + 0.5, y: Double(sumY) / Double(count) + 0.5),
                         bounds: CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1),
                         matchedSamples: count)
    }
}
