// ABOUTME: Pixel detectors for the reactive reflex engine on raw BGRA buffers: colour blob (with area bounds),
// ABOUTME: diff centroid against a reference grid, and coarse grayscale template matching (SAD with early exit).

import CoreGraphics
import Foundation

/// A borrowed BGRA8888 buffer (top-left origin), e.g. a locked CVPixelBuffer.
public struct BGRAView {
    public let base: UnsafeRawPointer
    public let width: Int
    public let height: Int
    public let bytesPerRow: Int

    public init(base: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int) {
        self.base = base
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
    }

    public var bounds: CGRect { CGRect(x: 0, y: 0, width: width, height: height) }

    @inline(__always) public func luma(_ x: Int, _ y: Int) -> Int {
        let p = base.assumingMemoryBound(to: UInt8.self) + y * bytesPerRow + x * 4
        return (77 * Int(p[2]) + 150 * Int(p[1]) + 29 * Int(p[0])) >> 8
    }
}

public struct Detection: Equatable, Sendable {
    /// Buffer pixels, top-left origin.
    public let point: CGPoint
    public let bounds: CGRect
    public let areaPx: Int
    /// 0 = perfect (template/diff score); 0 for colour blobs.
    public let score: Double
}

public enum ColorBlobDetector {
    public static func detect(_ view: BGRAView, roi: CGRect, rgb: [Int], tolerance: Int, minArea: Int, maxArea: Int,
                              stride: Int = 2) -> Detection? {
        guard rgb.count == 3,
              let blob = ColorBlobFinder.find(base: view.base, width: view.width, height: view.height, bytesPerRow: view.bytesPerRow,
                                              color: BGRAColor(r: UInt8(clamping: rgb[0]), g: UInt8(clamping: rgb[1]), b: UInt8(clamping: rgb[2])),
                                              tolerance: tolerance, roi: roi, stride: stride, minSamples: 1) else { return nil }
        let area = blob.matchedSamples * stride * stride
        guard area >= minArea, area <= maxArea else { return nil }
        return Detection(point: blob.centroid, bounds: blob.bounds, areaPx: area, score: 0)
    }
}

/// Luma samples of an ROI on a fixed stride grid; the diff detector compares new frames against it.
public struct LumaGrid: Equatable, Sendable {
    public let roi: CGRect
    public let stride: Int
    public let columns: Int
    public let rows: Int
    public let samples: [UInt8]

    public init(_ view: BGRAView, roi: CGRect, stride: Int) {
        let area = roi.intersection(view.bounds).integral
        self.stride = max(1, stride)
        self.roi = area.isNull ? .zero : area
        columns = area.isNull ? 0 : max(0, Int(area.width) / self.stride)
        rows = area.isNull ? 0 : max(0, Int(area.height) / self.stride)
        var out = [UInt8](repeating: 0, count: columns * rows)
        for r in 0..<rows {
            let y = Int(area.minY) + r * self.stride
            for c in 0..<columns {
                out[r * columns + c] = UInt8(clamping: view.luma(Int(area.minX) + c * self.stride, y))
            }
        }
        samples = out
    }
}

public enum DiffCentroidDetector {
    /// Centroid of grid samples whose luma differs from `reference` by more than `threshold`.
    public static func detect(_ view: BGRAView, reference: LumaGrid, threshold: Int, minArea: Int, maxArea: Int) -> Detection? {
        guard reference.columns > 0, reference.rows > 0 else { return nil }
        let s = reference.stride
        var count = 0, sumX = 0, sumY = 0
        var minX = Int.max, minY = Int.max, maxX = Int.min, maxY = Int.min
        for r in 0..<reference.rows {
            let y = Int(reference.roi.minY) + r * s
            guard y < view.height else { break }
            for c in 0..<reference.columns {
                let x = Int(reference.roi.minX) + c * s
                guard x < view.width else { break }
                if abs(view.luma(x, y) - Int(reference.samples[r * reference.columns + c])) > threshold {
                    count += 1; sumX += x; sumY += y
                    minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
                }
            }
        }
        let area = count * s * s
        guard count > 0, area >= minArea, area <= maxArea else { return nil }
        return Detection(point: CGPoint(x: Double(sumX) / Double(count), y: Double(sumY) / Double(count)),
                         bounds: CGRect(x: minX, y: minY, width: maxX - minX + s, height: maxY - minY + s), areaPx: area, score: 0)
    }
}

/// Grayscale template captured from a basis frame and searched at a coarse scale.
public struct TemplateMatcher: Sendable {
    public let factor: Int
    public let width: Int
    public let height: Int
    public let pixels: [UInt8]
    /// Size of the template in buffer pixels.
    public let sourceSize: CGSize

    /// `factor` is chosen so the coarse template's long edge is ~12–16 samples (fast, still discriminative).
    public init?(_ view: BGRAView, rect: CGRect) {
        let area = rect.intersection(view.bounds).integral
        guard !area.isNull, area.width >= 4, area.height >= 4 else { return nil }
        let f = max(1, Int(max(area.width, area.height)) / 14)
        let w = Int(area.width) / f, h = Int(area.height) / f
        guard w >= 2, h >= 2 else { return nil }
        var out = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                out[y * w + x] = UInt8(clamping: view.luma(Int(area.minX) + x * f, Int(area.minY) + y * f))
            }
        }
        factor = f
        width = w
        height = h
        pixels = out
        sourceSize = area.size
    }

    /// Best match inside `roi` whose mean absolute luma difference is ≤ `maxMeanDiff` (0..255).
    public func detect(_ view: BGRAView, roi: CGRect, maxMeanDiff: Int) -> Detection? {
        let area = roi.intersection(view.bounds).integral
        guard !area.isNull else { return nil }
        let f = factor
        let cols = Int(area.width) / f, rows = Int(area.height) / f
        guard cols >= width, rows >= height else { return nil }
        // Coarse copy of the search area once (luma per coarse sample).
        var search = [UInt8](repeating: 0, count: cols * rows)
        for y in 0..<rows {
            for x in 0..<cols {
                search[y * cols + x] = UInt8(clamping: view.luma(Int(area.minX) + x * f, Int(area.minY) + y * f))
            }
        }
        let limit = maxMeanDiff * width * height
        var best = limit + 1, bestX = -1, bestY = -1
        search.withUnsafeBufferPointer { s in
            pixels.withUnsafeBufferPointer { t in
                for oy in 0...(rows - height) {
                    for ox in 0...(cols - width) {
                        var sad = 0
                        var ty = 0
                        while ty < height, sad < best {
                            let srow = (oy + ty) * cols + ox, trow = ty * width
                            for tx in 0..<width { sad += abs(Int(s[srow + tx]) - Int(t[trow + tx])) }
                            ty += 1
                        }
                        if sad < best {
                            best = sad
                            bestX = ox
                            bestY = oy
                        }
                    }
                }
            }
        }
        guard bestX >= 0, best <= limit else { return nil }
        let origin = CGPoint(x: area.minX + CGFloat(bestX * f), y: area.minY + CGFloat(bestY * f))
        let bounds = CGRect(origin: origin, size: sourceSize)
        return Detection(point: CGPoint(x: bounds.midX, y: bounds.midY), bounds: bounds, areaPx: Int(sourceSize.width * sourceSize.height),
                         score: Double(best) / Double(width * height))
    }
}
