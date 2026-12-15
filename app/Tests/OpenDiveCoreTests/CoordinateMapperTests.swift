// ABOUTME: Tests 0..1000 normalization against logical display bounds, including negative multi-monitor origins.
// ABOUTME: Also covers clamping, rect clipping, overlay-local mapping, and Quartz↔Cocoa flips.

import CoreGraphics
import XCTest
@testable import OpenDiveCore

final class CoordinateMapperTests: XCTestCase {
    let primary = CoordinateMapper(displayBounds: CGRect(x: 0, y: 0, width: 1440, height: 900))
    /// Secondary display to the left of and above the primary.
    let leftDisplay = CoordinateMapper(displayBounds: CGRect(x: -2560, y: -300, width: 2560, height: 1440))

    func testCenterAndOrigin() {
        XCTAssertEqual(primary.globalPoint(nx: 500, ny: 500), CGPoint(x: 720, y: 450))
        XCTAssertEqual(primary.globalPoint(nx: 0, ny: 0), CGPoint(x: 0, y: 0))
    }

    func testMaxEdgeStaysOnDisplay() {
        let p = primary.globalPoint(nx: 1000, ny: 1000)
        XCTAssertEqual(p, CGPoint(x: 1439, y: 899))
        XCTAssertTrue(primary.contains(p))
    }

    func testNegativeOffsetDisplay() {
        XCTAssertEqual(leftDisplay.globalPoint(nx: 500, ny: 500), CGPoint(x: -1280, y: 420))
        let n = leftDisplay.normalized(CGPoint(x: -1280, y: 420))
        XCTAssertEqual(n.x, 500)
        XCTAssertEqual(n.y, 500)
    }

    func testClampsOutOfRangeAndNonFinite() {
        XCTAssertEqual(primary.globalPoint(nx: -50, ny: 2000), CGPoint(x: 0, y: 899))
        XCTAssertEqual(primary.globalPoint(nx: .nan, ny: .infinity), CGPoint(x: 0, y: 0))
        let n = primary.normalized(CGPoint(x: 5000, y: -10))
        XCTAssertEqual(n.x, 1000)
        XCTAssertEqual(n.y, 0)
    }

    func testRoundTripWithinOneUnit() {
        for nx in stride(from: 0.0, through: 999.0, by: 37.0) {
            let g = leftDisplay.globalPoint(nx: nx, ny: 1000 - nx)
            let back = leftDisplay.normalized(g)
            XCTAssertLessThanOrEqual(abs(Double(back.x) - nx), 1)
            XCTAssertLessThanOrEqual(abs(Double(back.y) - (1000 - nx)), 1)
        }
    }

    func testNormalizedBoundsClipsAndRejectsOffscreen() {
        XCTAssertEqual(primary.normalizedBounds(CGRect(x: 720, y: 450, width: 144, height: 90)), [500, 500, 600, 600])
        XCTAssertEqual(primary.normalizedBounds(CGRect(x: -100, y: -100, width: 244, height: 190)), [0, 0, 100, 100])
        XCTAssertNil(primary.normalizedBounds(CGRect(x: 2000, y: 0, width: 10, height: 10)))
    }

    func testLocalMappingForOverlay() {
        XCTAssertEqual(leftDisplay.localPoint(nx: 250, ny: 500), CGPoint(x: 640, y: 720))
        XCTAssertEqual(primary.localRect([600, 600, 500, 500]), CGRect(x: 720, y: 450, width: 144, height: 90))
        XCTAssertNil(primary.localRect([1, 2, 3]))
    }

    func testQuartzCocoaFlipIsInvolution() {
        let r = CGRect(x: 10, y: 20, width: 100, height: 50)
        let cocoa = ScreenSpace.cocoaRect(fromQuartz: r, primaryHeight: 900)
        XCTAssertEqual(cocoa, CGRect(x: 10, y: 830, width: 100, height: 50))
        XCTAssertEqual(ScreenSpace.quartzRect(fromCocoa: cocoa, primaryHeight: 900), r)
        XCTAssertEqual(ScreenSpace.quartzPoint(fromCocoa: CGPoint(x: 5, y: 900), primaryHeight: 900), CGPoint(x: 5, y: 0))
    }

    func testTargetResolverPrefersElementThenCoordinates() throws {
        let lookup: (String) -> CGRect? = { $0 == "e1" ? CGRect(x: 100, y: 100, width: 20, height: 10) : nil }
        XCTAssertEqual(try TargetResolver.resolve(x: 500, y: 500, elementId: "e1", mapper: primary, elementLookup: lookup), CGPoint(x: 110, y: 105))
        XCTAssertEqual(try TargetResolver.resolve(x: 500, y: 500, elementId: "e9", mapper: primary, elementLookup: lookup), CGPoint(x: 720, y: 450))
        XCTAssertThrowsError(try TargetResolver.resolve(x: nil, y: nil, elementId: "e9", mapper: primary, elementLookup: lookup))
        XCTAssertThrowsError(try TargetResolver.resolve(x: 1, y: nil, elementId: nil, mapper: primary, elementLookup: lookup))
    }

    func testEasedPathEndsAtTarget() {
        let path = TargetResolver.easedPath(from: .zero, to: CGPoint(x: 100, y: 50), steps: 10)
        XCTAssertEqual(path.count, 10)
        XCTAssertEqual(path.last, CGPoint(x: 100, y: 50))
        XCTAssertGreaterThan(path[0].x, 10, "ease-out moves fast at first")
    }
}
