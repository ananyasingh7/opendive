// ABOUTME: Perceptual diff gate (SPEC §4.1): 64×36 luminance thumbnail + mean-squared-error comparison.
// ABOUTME: Works on raw BGRA bytes so it can run directly on a locked CVPixelBuffer without copies.

import Foundation

public struct LuminanceThumbnail: Equatable, Sendable {
    public static let width = 64
    public static let height = 36

    /// Row-major 0..255 luminance samples, `width * height` long.
    public let samples: [UInt8]

    public init(samples: [UInt8]) {
        precondition(samples.count == Self.width * Self.height, "thumbnail must be 64×36")
        self.samples = samples
    }

    /// Box-samples a BGRA8888 buffer down to 64×36 Rec.601 luma.
    /// - Parameters:
    ///   - base: Pointer to the first pixel row.
    ///   - width/height: Source dimensions in pixels.
    ///   - bytesPerRow: Source stride (may include padding).
    public static func fromBGRA(base: UnsafeRawPointer, width: Int, height: Int, bytesPerRow: Int) -> LuminanceThumbnail {
        guard width > 0, height > 0 else { return LuminanceThumbnail(samples: [UInt8](repeating: 0, count: Self.width * Self.height)) }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        // Sample a sparse grid inside each cell: accurate enough for change detection and well under 1 ms.
        let samplesPerAxis = 4
        // Column byte offsets of every sample (64 cells × 4), computed once per frame on the stack, not per row.
        let samples = withUnsafeTemporaryAllocation(of: Int.self, capacity: Self.width * samplesPerAxis) { xOffsets in
            for tx in 0..<Self.width {
                let x0 = tx * width / Self.width
                let x1 = max(x0 + 1, (tx + 1) * width / Self.width)
                for sx in 0..<samplesPerAxis { xOffsets[tx * samplesPerAxis + sx] = min(width - 1, x0 + (x1 - x0) * sx / samplesPerAxis) * 4 }
            }
            // The one heap allocation: the thumbnail's own storage (kept by the ring / diff gate), written in place.
            return [UInt8](unsafeUninitializedCapacity: Self.width * Self.height) { out, initialized in
                for ty in 0..<Self.height {
                    let y0 = ty * height / Self.height
                    let y1 = max(y0 + 1, (ty + 1) * height / Self.height)
                    for tx in 0..<Self.width {
                        var sum = 0
                        for sy in 0..<samplesPerAxis {
                            let row = bytes + min(height - 1, y0 + (y1 - y0) * sy / samplesPerAxis) * bytesPerRow
                            for sx in 0..<samplesPerAxis {
                                let p = row + xOffsets[tx * samplesPerAxis + sx]
                                sum += (299 * Int(p[2]) + 587 * Int(p[1]) + 114 * Int(p[0])) / 1000
                            }
                        }
                        out[ty * Self.width + tx] = UInt8(clamping: sum / (samplesPerAxis * samplesPerAxis))
                    }
                }
                initialized = Self.width * Self.height
            }
        }
        return LuminanceThumbnail(samples: samples)
    }

    /// Mean squared error normalized to 0..1 (integer accumulation: exact, no per-cell Double conversions).
    public func meanSquaredError(to other: LuminanceThumbnail) -> Double {
        let total = samples.withUnsafeBufferPointer { a in
            other.samples.withUnsafeBufferPointer { b in
                var sum = 0
                for i in 0..<a.count {
                    let d = Int(a[i]) - Int(b[i])
                    sum += d * d
                }
                return sum
            }
        }
        return Double(total) / Double(samples.count) / (255.0 * 255.0)
    }

    /// Fraction (0..1) of cells whose luma changed by more than `cellThreshold`.
    public func changedFraction(to other: LuminanceThumbnail, cellThreshold: Int = 12) -> Double {
        let changed = samples.withUnsafeBufferPointer { a in
            other.samples.withUnsafeBufferPointer { b in
                var count = 0
                for i in 0..<a.count where abs(Int(a[i]) - Int(b[i])) > cellThreshold { count += 1 }
                return count
            }
        }
        return Double(changed) / Double(samples.count)
    }
}

/// Stateful gate: reports whether a new thumbnail differs meaningfully from the last accepted one.
public struct PerceptualDiffGate: Sendable {
    /// MSE above which a frame is considered changed. ~0.0004 ≈ a caret blink is ignored, a menu opening is not.
    public var mseThreshold: Double
    public private(set) var reference: LuminanceThumbnail?

    public init(mseThreshold: Double = 0.0004) {
        self.mseThreshold = mseThreshold
    }

    /// Returns true (and adopts `thumbnail` as the new reference) if it differs from the reference.
    public mutating func evaluate(_ thumbnail: LuminanceThumbnail) -> Bool {
        guard let ref = reference else {
            reference = thumbnail
            return true
        }
        if ref.meanSquaredError(to: thumbnail) > mseThreshold {
            reference = thumbnail
            return true
        }
        return false
    }

    public mutating func reset() { reference = nil }
}
