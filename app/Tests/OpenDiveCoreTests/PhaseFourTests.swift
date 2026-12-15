// ABOUTME: Phase 4 unit tests: BufferPool recycling and bounds, pooled ScaledBitmap correctness (stale storage fully
// ABOUTME: overwritten), allocation-free template scratch, thumbnail/diff math parity and colour-blob range compare.

import CoreGraphics
import XCTest
@testable import OpenDiveCore

final class BufferPoolTests: XCTestCase {
    func testReusesSameSizeAndCountsHits() {
        let pool = BufferPool(maxPerSize: 2, maxRetainedBytes: 1 << 20)
        let a = pool.take(byteCount: 4096)
        pool.give(a, byteCount: 4096)
        let b = pool.take(byteCount: 4096)
        XCTAssertEqual(a, b, "same-size buffer must be recycled")
        XCTAssertEqual(pool.stats.hits, 1)
        XCTAssertEqual(pool.stats.misses, 1)
        pool.give(b, byteCount: 4096)
        XCTAssertEqual(pool.stats.retainedBytes, 4096)
    }

    func testDifferentSizesDoNotMix() {
        let pool = BufferPool()
        let a = pool.take(byteCount: 1024)
        pool.give(a, byteCount: 1024)
        let b = pool.take(byteCount: 2048)
        XCTAssertEqual(pool.stats.hits, 0)
        pool.give(b, byteCount: 2048)
        XCTAssertEqual(pool.stats.retainedBytes, 3072)
    }

    func testBoundsPerSizeAndTotal() {
        let pool = BufferPool(maxPerSize: 2, maxRetainedBytes: 10_000)
        let buffers = (0..<4).map { _ in pool.take(byteCount: 3000) }
        buffers.forEach { pool.give($0, byteCount: 3000) }
        XCTAssertEqual(pool.stats.retainedBytes, 6000, "only maxPerSize kept")
        let big = pool.take(byteCount: 8000)
        pool.give(big, byteCount: 8000)
        XCTAssertEqual(pool.stats.retainedBytes, 8000, "total cap respected: the stale 3000s made room for the size in use")
        let huge = pool.take(byteCount: 20_000)
        pool.give(huge, byteCount: 20_000)
        XCTAssertEqual(pool.stats.retainedBytes, 8000, "a buffer larger than the whole cap is never kept")
        pool.drain()
        XCTAssertEqual(pool.stats.retainedBytes, 0)
    }

    /// Live bench (Final verification): retained buffers of earlier frame sizes filled the 16 MB cap, so a new size
    /// (896 px after 1440/1024) missed 200/200 times. The least-recently-used sizes now make room.
    func testNewSizeEvictsLeastRecentlyUsedSizes() {
        let pool = BufferPool(maxPerSize: 2, maxRetainedBytes: 10_000)
        let a = (0..<2).map { _ in pool.take(byteCount: 3000) } // oldest size
        a.forEach { pool.give($0, byteCount: 3000) }
        let b = pool.take(byteCount: 4000)
        pool.give(b, byteCount: 4000)
        XCTAssertEqual(pool.stats.retainedBytes, 10_000)
        pool.give(pool.take(byteCount: 4000), byteCount: 4000) // b recently used; hit
        let before = pool.stats
        for _ in 0..<5 { pool.give(pool.take(byteCount: 5000), byteCount: 5000) } // new size, steady state
        let after = pool.stats
        XCTAssertEqual(after.misses - before.misses, 1, "only the first take of the new size allocates")
        XCTAssertEqual(after.hits - before.hits, 4)
        XCTAssertLessThanOrEqual(after.retainedBytes, 10_000)
        let reused = pool.take(byteCount: 4000) // recently used size survived; the oldest (3000) was evicted
        XCTAssertEqual(pool.stats.hits - after.hits, 1)
        pool.give(reused, byteCount: 4000)
        pool.drain()
    }

    func testAlignment() {
        let pool = BufferPool()
        let p = pool.take(byteCount: 100)
        XCTAssertEqual(Int(bitPattern: p) % BufferPool.alignment, 0)
        pool.give(p, byteCount: 100)
    }

    func testConcurrentTakeGiveIsSafe() {
        let pool = BufferPool(maxPerSize: 8)
        DispatchQueue.concurrentPerform(iterations: 2000) { i in
            let size = 1024 * (1 + i % 3)
            let p = pool.take(byteCount: size)
            p.storeBytes(of: UInt8(i & 0xFF), as: UInt8.self)
            pool.give(p, byteCount: size)
        }
        let s = pool.stats
        XCTAssertEqual(s.hits + s.misses, 2000)
        XCTAssertLessThanOrEqual(s.retainedBytes, 8 * (1024 + 2048 + 3072))
    }
}

final class PooledScaledBitmapTests: XCTestCase {
    private func solid(_ w: Int, _ h: Int, _ bgra: [UInt8]) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        for i in 0..<(w * h) { bytes.replaceSubrange((i * 4)..<(i * 4 + 4), with: bgra) }
        return bytes
    }

    /// A recycled buffer still holds the previous frame; scale must overwrite every pixel (no stale/unredacted leak).
    func testRecycledStorageIsFullyOverwritten() throws {
        let pool = BufferPool()
        let w = 200, h = 100
        let red = solid(w, h, [0, 0, 255, 255]), blue = solid(w, h, [255, 0, 0, 255])
        let size = CGSize(width: 50, height: 25)
        var firstPointer: UnsafeMutableRawPointer?
        do {
            let first = try XCTUnwrap(red.withUnsafeBytes {
                VImageComposer.scale(BGRAView(base: $0.baseAddress!, width: w, height: h, bytesPerRow: w * 4),
                                     crop: CGRect(x: 0, y: 0, width: w, height: h), to: size, pool: pool)
            })
            firstPointer = first.data
        }
        let second = try XCTUnwrap(blue.withUnsafeBytes {
            VImageComposer.scale(BGRAView(base: $0.baseAddress!, width: w, height: h, bytesPerRow: w * 4),
                                 crop: CGRect(x: 0, y: 0, width: w, height: h), to: size, pool: pool)
        })
        XCTAssertEqual(second.data, firstPointer, "second frame reuses the first frame's storage")
        let px = second.data.assumingMemoryBound(to: UInt8.self)
        for i in 0..<(second.width * second.height) {
            XCTAssertEqual(px[i * 4], 255, "blue")
            XCTAssertEqual(px[i * 4 + 2], 0, "no stale red at pixel \(i)")
        }
    }

    func testUnpooledBitmapStillWorks() throws {
        let w = 8, h = 8
        let bytes = solid(w, h, [10, 20, 30, 255])
        let bitmap = try XCTUnwrap(bytes.withUnsafeBytes {
            VImageComposer.scale(BGRAView(base: $0.baseAddress!, width: w, height: h, bytesPerRow: w * 4),
                                 crop: CGRect(x: 0, y: 0, width: w, height: h), to: CGSize(width: 4, height: 4), pool: nil)
        })
        XCTAssertEqual(bitmap.data.load(fromByteOffset: 2, as: UInt8.self), 30)
        XCTAssertNotNil(bitmap.jpeg(quality: 70))
    }

    func testSteadyStateFramesHitThePool() throws {
        let pool = BufferPool()
        let w = 640, h = 360
        let bytes = solid(w, h, [1, 2, 3, 255])
        for _ in 0..<20 {
            _ = bytes.withUnsafeBytes {
                VImageComposer.scale(BGRAView(base: $0.baseAddress!, width: w, height: h, bytesPerRow: w * 4),
                                     crop: CGRect(x: 0, y: 0, width: w, height: h), to: CGSize(width: 320, height: 180), pool: pool)
            }
        }
        // Per frame: one bitmap + one vImage temp buffer; only the first frame allocates.
        XCTAssertLessThanOrEqual(pool.stats.misses, 2)
        XCTAssertGreaterThanOrEqual(pool.stats.hits, 38)
    }

    func testVideoToolboxEncodesPooledBitmap() throws {
        let f = Phase3PerfTests.frame
        let bitmap = try XCTUnwrap(f.bytes.withUnsafeBytes {
            VImageComposer.scale(BGRAView(base: $0.baseAddress!, width: f.width, height: f.height, bytesPerRow: f.bpr),
                                 crop: CGRect(x: 0, y: 0, width: f.width, height: f.height), to: CGSize(width: 768, height: 427))
        })
        let a = try XCTUnwrap(HardwareJPEGEncoder.shared.encode(bitmap, quality: 65))
        let b = try XCTUnwrap(HardwareJPEGEncoder.shared.encode(bitmap, quality: 65))
        XCTAssertEqual(a.prefix(2), Data([0xFF, 0xD8]))
        XCTAssertEqual(a.count, b.count, accuracy: a.count / 50, "cached quality setting gives stable output")
    }
}

final class DetectorScratchTests: XCTestCase {
    func testScratchMatchesFreshAndStopsGrowing() throws {
        let f = Phase3PerfTests.frame
        try f.bytes.withUnsafeBytes { raw in
            let view = BGRAView(base: raw.baseAddress!, width: f.width, height: f.height, bytesPerRow: f.bpr)
            let button = CGRect(x: 1900, y: 1440 - 360, width: 220, height: 60)
            let template = try XCTUnwrap(TemplateMatcher(view, rect: button))
            let fresh = template.detect(view, roi: view.bounds, maxMeanDiff: 24)
            let scratch = DetectorScratch(initialCapacity: 16)
            let first = template.detect(view, roi: view.bounds, maxMeanDiff: 24, scratch: scratch)
            let growthsAfterFirst = scratch.growths
            for _ in 0..<5 { XCTAssertEqual(template.detect(view, roi: view.bounds, maxMeanDiff: 24, scratch: scratch), fresh) }
            XCTAssertEqual(first, fresh)
            XCTAssertEqual(scratch.growths, growthsAfterFirst, "steady state reuses the grid")
            XCTAssertEqual(try XCTUnwrap(fresh).point.x, button.midX, accuracy: Double(template.factor) + 1)
        }
    }
}

final class PhaseFourMathTests: XCTestCase {
    /// Reference implementation of the pre-Phase-4 thumbnail (per-cell coordinate math, Double MSE).
    private func referenceThumbnail(_ bytes: UnsafeRawBufferPointer, w: Int, h: Int, bpr: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 64 * 36)
        let b = bytes.bindMemory(to: UInt8.self)
        for ty in 0..<36 {
            let y0 = ty * h / 36, y1 = max(y0 + 1, (ty + 1) * h / 36)
            for tx in 0..<64 {
                let x0 = tx * w / 64, x1 = max(x0 + 1, (tx + 1) * w / 64)
                var sum = 0
                for sy in 0..<4 {
                    let y = min(h - 1, y0 + (y1 - y0) * sy / 4)
                    for sx in 0..<4 {
                        let x = min(w - 1, x0 + (x1 - x0) * sx / 4)
                        let o = y * bpr + x * 4
                        sum += (299 * Int(b[o + 2]) + 587 * Int(b[o + 1]) + 114 * Int(b[o])) / 1000
                    }
                }
                out[ty * 64 + tx] = UInt8(clamping: sum / 16)
            }
        }
        return out
    }

    func testThumbnailMatchesReferenceExactly() {
        let f = Phase3PerfTests.frame
        f.bytes.withUnsafeBytes { raw in
            let fast = LuminanceThumbnail.fromBGRA(base: raw.baseAddress!, width: f.width, height: f.height, bytesPerRow: f.bpr)
            XCTAssertEqual(fast.samples, referenceThumbnail(raw, w: f.width, h: f.height, bpr: f.bpr))
        }
        // Odd, tiny sizes (fewer pixels than cells) too.
        var small = [UInt8](repeating: 0, count: 7 * 5 * 4)
        for i in small.indices { small[i] = UInt8((i * 37) & 0xFF) }
        small.withUnsafeBytes { raw in
            XCTAssertEqual(LuminanceThumbnail.fromBGRA(base: raw.baseAddress!, width: 7, height: 5, bytesPerRow: 28).samples,
                           referenceThumbnail(raw, w: 7, h: 5, bpr: 28))
        }
    }

    func testIntegerMSEMatchesDouble() {
        let a = LuminanceThumbnail(samples: (0..<2304).map { UInt8($0 % 251) })
        let b = LuminanceThumbnail(samples: (0..<2304).map { UInt8(($0 * 7) % 256) })
        var expected = 0.0
        for i in 0..<2304 {
            let d = Double(Int(a.samples[i]) - Int(b.samples[i]))
            expected += d * d
        }
        expected = expected / 2304 / (255 * 255)
        XCTAssertEqual(a.meanSquaredError(to: b), expected, accuracy: 1e-12)
        XCTAssertEqual(a.meanSquaredError(to: a), 0)
    }

    func testColorBlobUnsignedRangeMatchesAbs() {
        // Every channel value against targets at the edges (0, 255) and middle, with several tolerances.
        let w = 256, h = 1
        var bytes = [UInt8](repeating: 0, count: w * 4)
        for x in 0..<w { bytes[x * 4] = UInt8(x); bytes[x * 4 + 1] = UInt8(x); bytes[x * 4 + 2] = UInt8(x); bytes[x * 4 + 3] = 255 }
        for target in [0, 1, 100, 254, 255] {
            for tol in [0, 5, 24, 300] {
                let blob = bytes.withUnsafeBytes {
                    ColorBlobFinder.find(base: $0.baseAddress!, width: w, height: h, bytesPerRow: w * 4,
                                         color: BGRAColor(r: UInt8(target), g: UInt8(target), b: UInt8(target)),
                                         tolerance: tol, stride: 1, minSamples: 1)
                }
                let expected = (0..<w).filter { abs($0 - target) <= tol }.count
                XCTAssertEqual(blob?.matchedSamples ?? 0, expected, "target \(target) tol \(tol)")
            }
        }
    }
}

final class LiveInputGateTests: XCTestCase {
    /// Mutable frontmost bundle for the provider.
    private final class Front: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?
        init(_ v: String?) { value = v }
        func set(_ v: String?) { lock.withLock { value = v } }
        func get() -> String? { lock.withLock { value } }
    }

    func testClearWhileNormalAppFrontmost() {
        let front = Front("com.apple.iCal")
        let gate = LiveInputGate { front.get() }
        XCTAssertTrue(gate.clear("step 1"))
        XCTAssertTrue(gate.clear("step 2"))
        XCTAssertFalse(gate.isTripped)
        XCTAssertNil(gate.abortReason)
        XCTAssertEqual(gate.checkCount, 2)
    }

    func testTripsOnEveryProtectedBundleWithExplicitMessage() {
        for bundle in InputPolicy.protectedFrontmostBundles {
            let gate = LiveInputGate { bundle.uppercased() } // case-insensitive, like the real bundle "com.apple.SecurityAgent"
            XCTAssertFalse(gate.clear("3b Calendar search typing"), bundle)
            let reason = gate.abortReason ?? ""
            XCTAssertTrue(reason.hasPrefix("ABORTED before 3b Calendar search typing"), reason)
            XCTAssertTrue(reason.contains(bundle.uppercased()), reason)
            XCTAssertTrue(reason.contains("no further input"), reason)
        }
    }

    func testLatchesAfterDialogDisappearsUntilReset() {
        let front = Front("com.apple.SecurityAgent")
        let gate = LiveInputGate { front.get() }
        XCTAssertFalse(gate.clear("1 mouse_move"))
        front.set("com.apple.iCal")
        XCTAssertFalse(gate.clear("2 focus_app"), "a run that saw the dialog must not resume posting input")
        XCTAssertTrue(gate.abortReason?.contains("1 mouse_move") == true, "first refusal is the recorded reason")
        gate.reset()
        XCTAssertTrue(gate.clear("rerun"))
    }

    func testNilFrontmostIsNotProtected() {
        XCTAssertTrue(LiveInputGate { nil }.clear("x"))
    }

    func testConcurrentChecksAreSafe() {
        let front = Front("com.apple.finder")
        let gate = LiveInputGate { front.get() }
        DispatchQueue.concurrentPerform(iterations: 500) { i in
            if i == 250 { front.set("com.apple.loginwindow") }
            gate.clear("c\(i)")
        }
        XCTAssertEqual(gate.checkCount, 500)
        XCTAssertTrue(gate.isTripped)
    }
}
