// ABOUTME: Tests for the perf-bench building blocks: percentile statistics, scoreboard rendering, colour-blob detection.

import CoreGraphics
import XCTest
@testable import OpenDiveCore

final class PerfStatsTests: XCTestCase {
    func testNearestRankPercentiles() {
        let stats = PerfStats((1...100).map(Double.init))
        XCTAssertEqual(stats.count, 100)
        XCTAssertEqual(stats.p50, 50)
        XCTAssertEqual(stats.p95, 95)
        XCTAssertEqual(stats.p99, 99)
        if case .object(let fields) = stats.json { XCTAssertEqual(fields["p99"], .number(99)) } else { XCTFail("stats json is an object") }
        XCTAssertEqual(stats.mean, 50.5, accuracy: 1e-9)
        XCTAssertEqual(stats.min, 1)
        XCTAssertEqual(stats.max, 100)
    }

    func testUnsortedAndSmallSamples() {
        XCTAssertEqual(PerfStats([9, 1, 5]).p50, 5)
        XCTAssertEqual(PerfStats([9, 1, 5]).p95, 9)
        XCTAssertEqual(PerfStats([4]).p95, 4)
        XCTAssertEqual(PerfStats([9, 1, 5]).p99, 9)
        XCTAssertEqual(PerfStats([]).count, 0)
        XCTAssertEqual(PerfStats([]).p95, 0)
    }

    func testTableHasSectionHeadersAndRows() {
        let table = PerfTable.render([
            PerfRow(section: "capture", metric: "hot_grab", stats: PerfStats([0.01, 0.02])),
            PerfRow(section: "encode", metric: "jpeg_1024_q65", stats: PerfStats([3, 4]), note: "41 KB"),
        ])
        XCTAssertTrue(table.contains("== capture =="))
        XCTAssertTrue(table.contains("== encode =="))
        XCTAssertTrue(table.contains("jpeg_1024_q65"))
        XCTAssertTrue(table.contains("41 KB"))
    }
}

final class ColorBlobFinderTests: XCTestCase {
    /// 200×100 BGRA buffer, background grey, a red 20×10 block at (150, 40).
    private func buffer() -> (data: [UInt8], width: Int, height: Int, bpr: Int) {
        let width = 200, height = 100, bpr = width * 4 + 32 // padded rows like CVPixelBuffer
        var data = [UInt8](repeating: 0, count: bpr * height)
        for y in 0..<height {
            for x in 0..<width {
                let i = y * bpr + x * 4
                let red = (150..<170).contains(x) && (40..<50).contains(y)
                data[i] = red ? 30 : 128     // B
                data[i + 1] = red ? 30 : 128 // G
                data[i + 2] = red ? 230 : 128 // R
                data[i + 3] = 255
            }
        }
        return (data, width, height, bpr)
    }

    func testFindsCentroidAndBounds() {
        let b = buffer()
        let blob = b.data.withUnsafeBytes {
            ColorBlobFinder.find(base: $0.baseAddress!, width: b.width, height: b.height, bytesPerRow: b.bpr,
                                 color: BGRAColor(r: 230, g: 30, b: 30), stride: 1)
        }
        XCTAssertNotNil(blob)
        XCTAssertEqual(blob?.centroid.x ?? 0, 160, accuracy: 0.6)
        XCTAssertEqual(blob?.centroid.y ?? 0, 45, accuracy: 0.6)
        XCTAssertEqual(blob?.bounds, CGRect(x: 150, y: 40, width: 20, height: 10))
        XCTAssertEqual(blob?.matchedSamples, 200)
    }

    func testStrideStillFindsTargetAndROIExcludesIt() {
        let b = buffer()
        b.data.withUnsafeBytes {
            let strided = ColorBlobFinder.find(base: $0.baseAddress!, width: b.width, height: b.height, bytesPerRow: b.bpr,
                                               color: BGRAColor(r: 230, g: 30, b: 30), stride: 4)
            XCTAssertEqual(strided?.centroid.x ?? 0, 160, accuracy: 3)
            let outside = ColorBlobFinder.find(base: $0.baseAddress!, width: b.width, height: b.height, bytesPerRow: b.bpr,
                                               color: BGRAColor(r: 230, g: 30, b: 30), roi: CGRect(x: 0, y: 0, width: 100, height: 100))
            XCTAssertNil(outside)
            let wrongColour = ColorBlobFinder.find(base: $0.baseAddress!, width: b.width, height: b.height, bytesPerRow: b.bpr,
                                                   color: BGRAColor(r: 30, g: 30, b: 230))
            XCTAssertNil(wrongColour)
        }
    }
}
