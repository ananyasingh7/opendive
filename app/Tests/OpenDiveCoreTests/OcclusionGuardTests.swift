// ABOUTME: R3 pre-click occlusion guard tests: unobstructed clicks pass, another app's window over the observed app is
// ABOUTME: refused (without naming it), own/alpha-0 windows ignored, stale lists skipped, cross-window clicks allowed.

import CoreGraphics
import OpenDiveCore
import XCTest

final class OcclusionGuardTests: XCTestCase {
    private let own: Int32 = 100
    private let now: UInt64 = 10_000_000_000
    private let calendar = StackWindow(pid: 200, bundleId: "com.apple.iCal", ownerName: "Calendar",
                                       bounds: CGRect(x: 100, y: 100, width: 1200, height: 800))
    private let rex = StackWindow(pid: 300, bundleId: "com.superlogical.rex", ownerName: "Rex",
                                  bounds: CGRect(x: 600, y: 300, width: 900, height: 700))
    private let safariSide = StackWindow(pid: 400, bundleId: "com.apple.Safari", ownerName: "Safari",
                                         bounds: CGRect(x: 1320, y: 100, width: 600, height: 800))

    private func check(_ point: CGPoint, _ windows: [StackWindow], expected: String? = "com.apple.iCal",
                       viaElement: Bool = false, ageMs: UInt64 = 20) -> OcclusionVerdict {
        OcclusionGuard.check(point: point, expectedBundleId: expected, viaElement: viaElement,
                             stack: WindowStackSnapshot(windows: windows, capturedAtNs: now - ageMs * 1_000_000),
                             nowNs: now, ownPID: own)
    }

    func testUnobstructedClickIsAllowed() {
        XCTAssertEqual(check(CGPoint(x: 300, y: 300), [rex, calendar]), .clear) // Rex is elsewhere
        XCTAssertEqual(check(CGPoint(x: 300, y: 300), [calendar, rex]), .clear)
    }

    func testAnotherAppAboveObservedAppIsRefused() {
        // Rex popped over Calendar between observation and click (the 18:17 incident).
        let verdict = check(CGPoint(x: 700, y: 400), [rex, calendar])
        XCTAssertEqual(verdict, .occluded(occluder: rex))
        XCTAssertTrue(OcclusionGuard.refusal.hasPrefix("occluded: "))
        XCTAssertFalse(OcclusionGuard.refusal.contains("Rex"), "the model-facing error must not name the other app")
    }

    func testElementTargetOutsideObservedWindowsStillRefusedWhenCovered() {
        // The AX element belongs to Calendar but Calendar's window list misses that spot (e.g. a popover/sheet).
        let sheetPoint = CGPoint(x: 1400, y: 950)
        XCTAssertEqual(check(sheetPoint, [rex, calendar], viaElement: true), .occluded(occluder: rex))
        XCTAssertEqual(check(sheetPoint, [rex, calendar], viaElement: false), .clear)
    }

    func testOwnWindowsAndInvisibleWindowsAreNotOccluders() {
        let orb = StackWindow(pid: own, bundleId: "com.opendive.app", ownerName: "OpenDive",
                              bounds: CGRect(x: 650, y: 350, width: 108, height: 108), layer: 25)
        let overlay = StackWindow(pid: own, bundleId: "com.opendive.app", ownerName: "OpenDive",
                                  bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080), layer: 101)
        let ghost = StackWindow(pid: 500, bundleId: "com.example.ghost", ownerName: "Ghost",
                                bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080), alpha: 0)
        XCTAssertEqual(check(CGPoint(x: 700, y: 400), [orb, overlay, ghost, calendar]), .clear)
    }

    func testFullCoverOverlayLayerIsTreatedAsClickThrough() {
        let recorder = StackWindow(pid: 600, bundleId: "com.example.recorder", ownerName: "Recorder",
                                   bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080), layer: 27)
        XCTAssertEqual(check(CGPoint(x: 700, y: 400), [recorder, calendar]), .overlayIgnored(overlay: recorder))
        // A *normal* window covering the whole target is a real occluder.
        let maximized = StackWindow(pid: 600, bundleId: "com.example.editor", ownerName: "Editor",
                                    bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        XCTAssertEqual(check(CGPoint(x: 700, y: 400), [maximized, calendar]), .occluded(occluder: maximized))
    }

    func testStaleOrMissingInventoryIsSkippedNotBlocked() {
        XCTAssertEqual(check(CGPoint(x: 700, y: 400), [rex, calendar], ageMs: 250), .skipped(.stale))
        XCTAssertEqual(check(CGPoint(x: 700, y: 400), [rex, calendar], ageMs: 1170), .skipped(.stale))
        XCTAssertEqual(check(CGPoint(x: 700, y: 400), [rex, calendar], ageMs: 249), .occluded(occluder: rex))
        XCTAssertEqual(OcclusionGuard.check(point: CGPoint(x: 700, y: 400), expectedBundleId: "com.apple.iCal", viaElement: false,
                                            stack: nil, nowNs: now, ownPID: own), .skipped(.noInventory))
        XCTAssertEqual(check(CGPoint(x: 700, y: 400), [rex, calendar], expected: nil), .skipped(.noExpectedApp))
    }

    func testIntentionalCrossWindowClickIsAllowed() {
        // Side-by-side Safari, outside Calendar's bounds: the model means to click Safari.
        XCTAssertEqual(check(CGPoint(x: 1500, y: 400), [calendar, safariSide]), .clear)
        XCTAssertEqual(check(CGPoint(x: 1500, y: 400), [safariSide, calendar]), .clear)
        // Desktop / Dock-free area: nothing under the point.
        XCTAssertEqual(check(CGPoint(x: 50, y: 1000), [calendar, safariSide]), .clear)
    }

    func testObservedAppGoneOrSameProcessWindowsPass() {
        // Calendar quit / hidden: nothing to protect.
        XCTAssertEqual(check(CGPoint(x: 700, y: 400), [rex]), .skipped(.expectedAppNotOnScreen))
        // Calendar's own popover window (same pid, layer 3) above its main window.
        let popover = StackWindow(pid: 200, bundleId: "com.apple.iCal", ownerName: "Calendar",
                                  bounds: CGRect(x: 650, y: 350, width: 300, height: 200), layer: 3)
        XCTAssertEqual(check(CGPoint(x: 700, y: 400), [popover, calendar]), .clear)
        // Bundle id comparison is case-insensitive (frame meta vs running-app casing).
        XCTAssertEqual(check(CGPoint(x: 300, y: 300), [calendar], expected: "COM.APPLE.ICAL"), .clear)
    }
}
