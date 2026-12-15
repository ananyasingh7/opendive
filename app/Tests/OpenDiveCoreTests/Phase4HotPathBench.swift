// ABOUTME: Offline Phase 4 hot-path jitter bench (no screen, no input): 300-iteration p50/p95/p99 for the per-frame
// ABOUTME: scale, JPEG encode, luminance thumbnail and reactive detectors. Prints `P4|…`; run with `swift test -c release`.

import CoreGraphics
import XCTest
@testable import OpenDiveCore

final class Phase4HotPathBench: XCTestCase {
    /// 300 in release (the numbers that matter); a smoke-sized run in debug so `swift test` stays fast.
    #if DEBUG
    static let iterations = 8
    #else
    static let iterations = 300
    #endif

    private func measure(_ name: String, _ n: Int = Phase4HotPathBench.iterations, _ body: () -> Void) {
        for _ in 0..<min(10, n) { body() } // warm caches / sessions
        var samples: [Double] = []
        samples.reserveCapacity(n)
        for _ in 0..<n {
            let t0 = MachClock.nowNs()
            body()
            samples.append(MachClock.ms(from: t0, to: MachClock.nowNs()))
        }
        let sorted = samples.sorted()
        print(String(format: "P4|%@|n=%d|p50=%.3f|p95=%.3f|p99=%.3f|max=%.3f", name, n,
                     PerfStats.percentile(sorted, 0.50), PerfStats.percentile(sorted, 0.95),
                     PerfStats.percentile(sorted, 0.99), sorted.last ?? 0))
    }

    func testHotPathJitter() throws {
        let f = Phase3PerfTests.frame
        try f.bytes.withUnsafeBytes { raw in
            let view = BGRAView(base: raw.baseAddress!, width: f.width, height: f.height, bytesPerRow: f.bpr)
            let full = view.bounds
            let size1024 = VImageComposer.targetSize(source: full.size, maxEdge: 1024)
            let size768 = VImageComposer.targetSize(source: full.size, maxEdge: 768)

            measure("scale_full_to_1024") { _ = VImageComposer.scale(view, crop: full, to: size1024) }
            measure("scale_1024+imageio_q75") { _ = VImageComposer.scale(view, crop: full, to: size1024)?.jpeg(quality: 75) }
            measure("scale_1024+videotoolbox_q65") {
                if let b = VImageComposer.scale(view, crop: full, to: size1024) { _ = HardwareJPEGEncoder.shared.encode(b, quality: 65) }
            }
            measure("scale_768+videotoolbox_q65") {
                if let b = VImageComposer.scale(view, crop: full, to: size768) { _ = HardwareJPEGEncoder.shared.encode(b, quality: 65) }
            }
            // Same-run A/B: identical work with pooling disabled (fresh allocation + vImage-internal temp each frame).
            measure("scale_full_to_1024[unpooled]") { _ = VImageComposer.scale(view, crop: full, to: size1024, pool: nil) }
            measure("scale_1024+videotoolbox_q65[unpooled]") {
                if let b = VImageComposer.scale(view, crop: full, to: size1024, pool: nil) { _ = HardwareJPEGEncoder.shared.encode(b, quality: 65) }
            }
            let roi = CGRect(x: 1300, y: 700, width: 1280, height: 720)
            measure("text_roi_copy_1280x720") { _ = VImageComposer.scale(view, crop: roi, to: roi.size) }
            measure("luminance_thumbnail_64x36") {
                _ = LuminanceThumbnail.fromBGRA(base: view.base, width: f.width, height: f.height, bytesPerRow: f.bpr)
            }
            let a = LuminanceThumbnail.fromBGRA(base: view.base, width: f.width, height: f.height, bytesPerRow: f.bpr)
            measure("diff_gate_mse_x60") { for _ in 0..<60 { _ = a.meanSquaredError(to: a) } }
            measure("color_blob_full") {
                _ = ColorBlobDetector.detect(view, roi: full, rgb: [31, 153, 77], tolerance: 24, minArea: 50, maxArea: 1_000_000)
            }
            let reference = LumaGrid(view, roi: full, stride: 3)
            measure("diff_centroid_full") {
                _ = DiffCentroidDetector.detect(view, reference: reference, threshold: 28, minArea: 16, maxArea: .max)
            }
            let button = CGRect(x: 1900, y: 1440 - 360, width: 220, height: 60)
            let template = try XCTUnwrap(TemplateMatcher(view, rect: button))
            let scratch = DetectorScratch()
            measure("template_match_full") { _ = template.detect(view, roi: full, maxMeanDiff: 24, scratch: scratch) }
            let pool = BufferPool.shared.stats
            print("P4|buffer_pool|hits=\(pool.hits)|misses=\(pool.misses)|retained=\(pool.retainedBytes)|scratch_growths=\(scratch.growths)")
        }
    }
}
