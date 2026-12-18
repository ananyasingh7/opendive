// ABOUTME: Batch 1 / forensics A6: tight ultrawide framing around the target window (Freeform on the 5120×1440 Odyssey),
// ABOUTME: with size/aspect bounds, stickiness, minimal panning, and exact coordinate + pixel-crop round trips.

import CoreGraphics
import Foundation
import XCTest
@testable import OpenDiveCore

final class TightViewportTests: XCTestCase {
    /// The globe run's geometry (Quartz global, latest-app.jsonl `session/start` + forensics).
    let ultrawide = CGRect(x: 1920, y: -189, width: 5120, height: 1440)
    let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    let freeform = CGRect(x: 3980, y: 19, width: 1000, height: 700)
    let library = CGRect(x: 4417, y: 63, width: 326, height: 531)

    func tight(_ anchor: CGRect?, _ attached: [CGRect] = [], previous: CGRect? = nil, display: CGRect? = nil) -> CGRect {
        CaptureViewport.region(display: display ?? ultrawide, anchor: anchor, attached: attached, previous: previous, framing: .tight)
    }

    func testFreeformIsFramedTightlyNotIn2560x1440() {
        let region = tight(freeform)
        XCTAssertEqual(region, CGRect(x: 3948, y: -13, width: 1064, height: 764))
        XCTAssertTrue(region.contains(freeform))
        XCTAssertTrue(ultrawide.contains(region))
        // Points per frame pixel at max_edge 1024: was 2560 / 1024 = 2.5, now ≈ 1.04.
        XCTAssertLessThan(max(region.width, region.height) / 1024, 1.1)
        let legacy = CaptureViewport.region(display: ultrawide, anchor: freeform, attached: [], previous: nil)
        XCTAssertEqual(legacy.size, CGSize(width: 2560, height: 1440), "full-height framing is unchanged")
    }

    func testPopoverInsideTheWindowAndStickiness() {
        let first = tight(freeform)
        XCTAssertEqual(tight(freeform, [library], previous: first), first, "shape library popover: no re-zoom")
        XCTAssertEqual(tight(freeform.offsetBy(dx: 20, dy: 10), previous: first), first, "small nudge inside: no pan")
        // Coming from the old full-height viewport (4.4× the ideal area) re-frames immediately.
        let legacy = CGRect(x: 3200, y: -189, width: 2560, height: 1440)
        XCTAssertEqual(tight(freeform, previous: legacy), first)
    }

    func testAttachedInspectorOutsideTheWindowIsIncluded() {
        let inspector = CGRect(x: 5000, y: 40, width: 260, height: 600) // just right of Freeform
        let region = tight(freeform, [inspector])
        XCTAssertTrue(region.contains(freeform.union(inspector)))
        XCTAssertTrue(ultrawide.contains(region))
    }

    func testWindowMovedOutPansMinimallyWhenSizeIsUnchanged() {
        let first = tight(freeform)
        let moved = freeform.offsetBy(dx: 100, dy: 0) // right edge now 68 pt past the viewport's
        let region = tight(moved, previous: first)
        XCTAssertEqual(region.size, first.size)
        XCTAssertTrue(region.contains(moved))
        XCTAssertEqual(region.minX - first.minX, 100, "re-centres with the same margin (32) on both sides")
        XCTAssertEqual(region.minY, first.minY)
    }

    func testSmallWindowGetsMinimumContextAndAspectBounds() {
        let calculator = CGRect(x: 5000, y: 300, width: 230, height: 400)
        let region = tight(calculator)
        XCTAssertEqual(region.size, CGSize(width: 960, height: 600))
        XCTAssertTrue(region.contains(calculator))
        let tall = CGRect(x: 5000, y: -150, width: 300, height: 1300)
        let tallRegion = tight(tall)
        XCTAssertGreaterThanOrEqual(tallRegion.width / tallRegion.height, CaptureViewport.tightAspect.lowerBound - 0.01)
        XCTAssertTrue(tallRegion.contains(tall))
    }

    func testWideWindowAndEdgesAreClampedToTheDisplay() {
        let wide = CGRect(x: 2000, y: 0, width: 4000, height: 900)
        let region = tight(wide)
        XCTAssertTrue(region.contains(wide))
        XCTAssertTrue(ultrawide.contains(region))
        XCTAssertEqual(region.height, 1440, "aspect cap grows the height up to the display")
        let corner = CGRect(x: 6600, y: 900, width: 420, height: 340) // bottom-right corner
        let cornerRegion = tight(corner)
        XCTAssertEqual(cornerRegion.maxX, ultrawide.maxX)
        XCTAssertEqual(cornerRegion.maxY, ultrawide.maxY)
        XCTAssertTrue(cornerRegion.contains(corner))
    }

    func testNormalDisplaysAndMissingAnchors() {
        XCTAssertEqual(tight(CGRect(x: 100, y: 100, width: 600, height: 400), display: main), main)
        XCTAssertEqual(tight(nil), ultrawide)
        let prior = tight(freeform)
        XCTAssertEqual(tight(nil, previous: prior), prior)
        XCTAssertEqual(tight(CGRect(x: -900, y: 0, width: 400, height: 300), previous: prior), prior, "anchor off this display")
    }

    func testCoordinatesAndPixelCropRoundTripExactly() throws {
        let region = tight(freeform)
        let mapper = CoordinateMapper(displayBounds: region, surfaceBounds: ultrawide)
        let center = mapper.globalPoint(nx: 500, ny: 500)
        XCTAssertEqual(center.x, region.midX, accuracy: 0.5)
        XCTAssertEqual(center.y, region.midY, accuracy: 0.5)
        // The forensics' allowed click inside Freeform round-trips; Rex/Chrome points are outside the frame.
        let inside = CGPoint(x: 4580, y: 230)
        let n = mapper.normalized(inside)
        let back = mapper.globalPoint(nx: Double(n.x), ny: Double(n.y))
        XCTAssertEqual(back.x, inside.x, accuracy: 1.1)
        XCTAssertEqual(back.y, inside.y, accuracy: 1.1)
        XCTAssertFalse(region.contains(CGPoint(x: 5161, y: 139)))
        XCTAssertFalse(region.contains(CGPoint(x: 4429, y: -54)))
        // AX element (a toolbar button) → normalized bounds → its centre.
        let button = CGRect(x: 4600, y: 30, width: 28, height: 28)
        let b = try XCTUnwrap(mapper.normalizedBounds(button))
        let hit = mapper.globalPoint(nx: Double(b[0] + b[2]) / 2, ny: Double(b[1] + b[3]) / 2)
        XCTAssertTrue(button.insetBy(dx: -2, dy: -2).contains(hit))
        // Overlay surface is still the whole display.
        XCTAssertEqual(mapper.surfaceLocal(center), CGPoint(x: center.x - 1920, y: center.y + 189))
        // Not full height: the Core Image Y-flip matters, at scale 1 and 2.
        for scale in [CGFloat(1), 2] {
            let pixels = CGSize(width: ultrawide.width * scale, height: ultrawide.height * scale)
            let crop = CaptureViewport.pixelCrop(region: region, display: ultrawide, pixelSize: pixels)
            XCTAssertEqual(crop, CGRect(x: 2028 * scale, y: 176 * scale, width: 1064 * scale, height: 764 * scale))
            let ci = CaptureViewport.bottomLeftCrop(crop, pixelHeight: pixels.height)
            XCTAssertEqual(ci.minY, pixels.height - crop.maxY)
        }
    }
}
