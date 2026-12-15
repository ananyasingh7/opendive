// ABOUTME: Pixel detectors for the reactive reflex engine on raw BGRA buffers: colour blob (with area bounds),
// ABOUTME: diff centroid against a reference grid, and pyramid grayscale template matching with reusable scratch memory.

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
        guard count > 0 else { return nil }
        // Dense change (one solid region, the common case): the global centroid is the region's centre.
        let boxCells = ((maxX - minX) / s + 1) * ((maxY - minY) / s + 1)
        if count * 2 >= boxCells {
            let area = count * s * s
            guard area >= minArea, area <= maxArea else { return nil }
            return Detection(point: CGPoint(x: Double(sumX) / Double(count), y: Double(sumY) / Double(count)),
                             bounds: CGRect(x: minX, y: minY, width: maxX - minX + s, height: maxY - minY + s), areaPx: area, score: 0)
        }
        // Sparse: several separate changes (or one hollow one). Their midpoint can be empty space (live arena: a
        // 73 px miss on a 50 px target), so take the largest connected change.
        return largestCluster(view, reference: reference, threshold: threshold, minArea: minArea, maxArea: maxArea,
                              box: (c0: (minX - Int(reference.roi.minX)) / s, r0: (minY - Int(reference.roi.minY)) / s,
                                    c1: (maxX - Int(reference.roi.minX)) / s, r1: (maxY - Int(reference.roi.minY)) / s))
    }

    /// Connected components (8-neighbourhood, bridging 1-sample gaps) over the changed grid samples inside `box`.
    private static func largestCluster(_ view: BGRAView, reference: LumaGrid, threshold: Int, minArea: Int, maxArea: Int,
                                       box: (c0: Int, r0: Int, c1: Int, r1: Int)) -> Detection? {
        let s = reference.stride, cols = box.c1 - box.c0 + 1, rows = box.r1 - box.r0 + 1
        // 0 = unchanged, 1 = changed & unvisited, 2 = visited.
        var mask = [UInt8](repeating: 0, count: cols * rows)
        for r in 0..<rows {
            let gr = box.r0 + r, y = Int(reference.roi.minY) + gr * s
            for c in 0..<cols {
                let gc = box.c0 + c, x = Int(reference.roi.minX) + gc * s
                if abs(view.luma(x, y) - Int(reference.samples[gr * reference.columns + gc])) > threshold { mask[r * cols + c] = 1 }
            }
        }
        var best: (count: Int, sumX: Int, sumY: Int, minC: Int, minR: Int, maxC: Int, maxR: Int)?
        var stack: [Int] = []
        for start in 0..<mask.count where mask[start] == 1 {
            mask[start] = 2
            stack.append(start)
            var n = 0, sx = 0, sy = 0, minC = Int.max, minR = Int.max, maxC = Int.min, maxR = Int.min
            while let i = stack.popLast() {
                let r = i / cols, c = i % cols
                n += 1; sx += c; sy += r
                minC = min(minC, c); maxC = max(maxC, c); minR = min(minR, r); maxR = max(maxR, r)
                for dr in -2...2 {
                    let nr = r + dr
                    guard nr >= 0, nr < rows else { continue }
                    for dc in -2...2 {
                        let nc = c + dc
                        guard nc >= 0, nc < cols, mask[nr * cols + nc] == 1 else { continue }
                        mask[nr * cols + nc] = 2
                        stack.append(nr * cols + nc)
                    }
                }
            }
            if n > (best?.count ?? 0) { best = (n, sx, sy, minC, minR, maxC, maxR) }
        }
        guard let b = best else { return nil }
        let area = b.count * s * s
        guard area >= minArea, area <= maxArea else { return nil }
        let originX = Double(reference.roi.minX) + Double(box.c0 * s), originY = Double(reference.roi.minY) + Double(box.r0 * s)
        return Detection(point: CGPoint(x: originX + Double(b.sumX * s) / Double(b.count), y: originY + Double(b.sumY * s) / Double(b.count)),
                         bounds: CGRect(x: originX + Double(b.minC * s), y: originY + Double(b.minR * s),
                                        width: Double((b.maxC - b.minC + 1) * s), height: Double((b.maxR - b.minR + 1) * s)),
                         areaPx: area, score: 0)
    }

    /// True when, inside `bounds`, the frame matches `reference` again (≤10 % of grid samples differ): the change is the
    /// screen returning to how it looked before our click (e.g. the clicked target fading out), not a new target.
    public static func reverts(_ view: BGRAView, to reference: LumaGrid, within bounds: CGRect, threshold: Int) -> Bool {
        let s = reference.stride
        guard s > 0, reference.columns > 0, reference.rows > 0 else { return false }
        let area = bounds.intersection(reference.roi)
        guard !area.isNull, !area.isEmpty else { return false }
        let c0 = max(0, Int(((area.minX - reference.roi.minX) / CGFloat(s)).rounded(.up)))
        let r0 = max(0, Int(((area.minY - reference.roi.minY) / CGFloat(s)).rounded(.up)))
        let c1 = min(reference.columns - 1, Int((area.maxX - reference.roi.minX) / CGFloat(s)))
        let r1 = min(reference.rows - 1, Int((area.maxY - reference.roi.minY) / CGFloat(s)))
        guard c0 <= c1, r0 <= r1 else { return false }
        var total = 0, differing = 0
        for r in r0...r1 {
            let y = Int(reference.roi.minY) + r * s
            guard y < view.height else { break }
            for c in c0...c1 {
                let x = Int(reference.roi.minX) + c * s
                guard x < view.width else { break }
                total += 1
                if abs(view.luma(x, y) - Int(reference.samples[r * reference.columns + c])) > threshold { differing += 1 }
            }
        }
        return total > 0 && differing * 10 <= total
    }
}

/// Grayscale template captured from a basis frame, searched as a 3-level pyramid: a very coarse pass over the whole ROI
/// keeps the 8 best candidates (Phase 3 offline bench: 0.19 ms for 2589×1440, but only ~20 px accurate), then a coarse
/// (short side ≥ 8 samples) and a fine pass refine each candidate inside a ±2-step window.
public struct TemplateMatcher: Sendable {
    struct Level: Sendable {
        let factor: Int
        let width: Int
        let height: Int
        let pixels: [UInt8]
    }

    let scout: Level
    let coarse: Level
    let fine: Level
    /// Size of the template in buffer pixels.
    public let sourceSize: CGSize
    public var factor: Int { coarse.factor }
    public var width: Int { coarse.width }
    public var height: Int { coarse.height }

    public init?(_ view: BGRAView, rect: CGRect) {
        let area = rect.intersection(view.bounds).integral
        guard !area.isNull, area.width >= 4, area.height >= 4 else { return nil }
        let shortSide = Int(min(area.width, area.height)), longSide = Int(max(area.width, area.height))
        // Coarse: short side ≥ 8 samples, long side ≤ 48. Fine: about 3× denser.
        let coarseFactor = max(1, min(shortSide / 8, max(1, longSide / 48 + 1)))
        let fineFactor = max(1, coarseFactor / 3)
        func level(_ f: Int) -> Level? {
            let w = Int(area.width) / f, h = Int(area.height) / f
            guard w >= 2, h >= 2 else { return nil }
            var out = [UInt8](repeating: 0, count: w * h)
            for y in 0..<h {
                for x in 0..<w { out[y * w + x] = UInt8(clamping: view.luma(Int(area.minX) + x * f, Int(area.minY) + y * f)) }
            }
            return Level(factor: f, width: w, height: h, pixels: out)
        }
        let scoutFactor = max(coarseFactor, longSide / 14)
        guard let sc = level(scoutFactor), let c = level(coarseFactor), let fl = level(fineFactor) else { return nil }
        scout = sc
        coarse = c
        fine = fl
        sourceSize = area.size
    }

    typealias Placement = (x: Int, y: Int, sad: Int)

    /// Up to `keep` best placements of `level` with origins inside `origins` (buffer pixels, stepped by the level
    /// factor), at least half a template apart (non-maximum suppression), best first, written into `scratch.top`.
    private func search(_ view: BGRAView, level: Level, origins: CGRect, limit: Int, keep: Int, scratch: DetectorScratch) {
        scratch.top.removeAll(keepingCapacity: true)
        let f = level.factor
        let bounds = view.bounds
        let minX = max(0, Int(origins.minX)), minY = max(0, Int(origins.minY))
        let maxX = min(Int(bounds.width) - level.width * f, Int(origins.maxX))
        let maxY = min(Int(bounds.height) - level.height * f, Int(origins.maxY))
        guard maxX >= minX, maxY >= minY else { return }
        // Luma of every sample the search touches, once (coarse grid of the search window), in reused scratch memory.
        let cols = (maxX - minX) / f + level.width, rows = (maxY - minY) / f + level.height
        let g = scratch.grid(count: cols * rows)
        let lastX = Int(bounds.width) - 1, lastY = Int(bounds.height) - 1
        for y in 0..<rows {
            let sy = min(lastY, minY + y * f)
            for x in 0..<cols { g[y * cols + x] = UInt8(clamping: view.luma(min(lastX, minX + x * f), sy)) }
        }
        var cutoff = limit + 1 // SAD a placement must beat to enter `top`
        let separation = max(level.width, level.height) * f / 2
        level.pixels.withUnsafeBufferPointer { t in
            for oy in 0...((maxY - minY) / f) {
                for ox in 0...((maxX - minX) / f) {
                    var sad = 0
                    var ty = 0
                    while ty < level.height, sad < cutoff {
                        let grow = (oy + ty) * cols + ox, trow = ty * level.width
                        for tx in 0..<level.width { sad += abs(Int(g[grow + tx]) - Int(t[trow + tx])) }
                        ty += 1
                    }
                    guard sad < cutoff else { continue }
                    let x = minX + ox * f, y = minY + oy * f
                    if let near = scratch.top.firstIndex(where: { abs($0.x - x) < separation && abs($0.y - y) < separation }) {
                        if sad < scratch.top[near].sad { scratch.top[near] = (x, y, sad) }
                    } else {
                        scratch.top.append((x, y, sad))
                    }
                    scratch.top.sort { $0.sad < $1.sad }
                    if scratch.top.count > keep { scratch.top.removeLast() }
                    if scratch.top.count == keep { cutoff = scratch.top[keep - 1].sad }
                }
            }
        }
    }

    /// Best match inside `roi` whose mean absolute luma difference is ≤ `maxMeanDiff` (0..255). Pass a long-lived
    /// `scratch` (one per detecting queue) to make repeated calls allocation-free.
    public func detect(_ view: BGRAView, roi: CGRect, maxMeanDiff: Int, scratch: DetectorScratch? = nil) -> Detection? {
        let scratch = scratch ?? DetectorScratch()
        let area = roi.intersection(view.bounds).integral
        guard !area.isNull, area.width >= sourceSize.width, area.height >= sourceSize.height else { return nil }
        let origins = CGRect(x: area.minX, y: area.minY, width: area.width - sourceSize.width, height: area.height - sourceSize.height)
        // Scout: generous limit (coarse sampling blurs edges), keep 8 candidates.
        search(view, level: scout, origins: origins, limit: 2 * maxMeanDiff * scout.width * scout.height, keep: 8, scratch: scratch)
        guard !scratch.top.isEmpty else { return nil }
        scratch.candidates.removeAll(keepingCapacity: true)
        scratch.candidates.append(contentsOf: scratch.top)
        func refine(_ c: Placement, from step: Int, level: Level) -> Placement? {
            // ±2 steps: a coarse optimum can sit almost two steps from the true one (sampling phase).
            let s = CGFloat(2 * step)
            let window = CGRect(x: CGFloat(c.x) - s, y: CGFloat(c.y) - s, width: 2 * s, height: 2 * s)
                .intersection(origins.insetBy(dx: -0.5, dy: -0.5))
            search(view, level: level, origins: window, limit: Int.max / 4, keep: 1, scratch: scratch)
            return scratch.top.first
        }
        var coarseBest: Placement?
        for candidate in scratch.candidates {
            if let r = refine(candidate, from: scout.factor, level: coarse), r.sad < coarseBest?.sad ?? .max { coarseBest = r }
        }
        guard let rough = coarseBest, rough.sad <= maxMeanDiff * coarse.width * coarse.height else { return nil }
        let refined = refine(rough, from: coarse.factor, level: fine) ?? rough
        let score = Double(refined.sad) / Double(fine.width * fine.height)
        guard score <= Double(maxMeanDiff) else { return nil }
        let bounds = CGRect(origin: CGPoint(x: refined.x, y: refined.y), size: sourceSize)
        return Detection(point: CGPoint(x: bounds.midX, y: bounds.midY), bounds: bounds,
                         areaPx: Int(sourceSize.width * sourceSize.height), score: score)
    }
}

/// Reusable per-queue working memory for `TemplateMatcher.detect`: the luma search grid (grown, never shrunk) and the
/// candidate lists. Not thread-safe: own one per serial detection queue.
public final class DetectorScratch: @unchecked Sendable {
    private var storage: UnsafeMutablePointer<UInt8>
    public private(set) var capacity: Int
    /// Times the grid had to grow (stays flat in steady state).
    public private(set) var growths = 0
    var top: [TemplateMatcher.Placement] = []
    var candidates: [TemplateMatcher.Placement] = []

    public init(initialCapacity: Int = 64 * 1024) {
        capacity = max(1, initialCapacity)
        storage = .allocate(capacity: capacity)
        top.reserveCapacity(16)
        candidates.reserveCapacity(16)
    }

    deinit { storage.deallocate() }

    func grid(count: Int) -> UnsafeMutablePointer<UInt8> {
        if count > capacity {
            storage.deallocate()
            capacity = max(count, capacity * 2)
            storage = .allocate(capacity: capacity)
            growths += 1
        }
        return storage
    }
}
