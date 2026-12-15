// ABOUTME: R3 pre-click occlusion guard + A1 off-target tests: covered targets and stray raw clicks onto other apps are
// ABOUTME: refused (without naming them); own/alpha-0/system windows, stale lists and focus_app batches pass.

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
                       viaElement: Bool = false, focused: Bool = false, ageMs: UInt64 = 20) -> OcclusionVerdict {
        OcclusionGuard.check(point: point, expectedBundleId: expected, viaElement: viaElement, focusedInBatch: focused,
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
        // The same spot as a raw point is a stray click onto Rex (A1).
        XCTAssertEqual(check(sheetPoint, [rex, calendar], viaElement: false), .offTarget(window: rex))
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
        // Side-by-side Safari after a focus_app in the same batch: the model means to click Safari.
        XCTAssertEqual(check(CGPoint(x: 1500, y: 400), [calendar, safariSide], focused: true), .clear)
        XCTAssertEqual(check(CGPoint(x: 1500, y: 400), [safariSide, calendar], focused: true), .clear)
        // Without focus_app it is an off-target raw click (A1).
        XCTAssertEqual(check(CGPoint(x: 1500, y: 400), [calendar, safariSide]), .offTarget(window: safariSide))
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

    // MARK: A1 off-target, exact geometry from the "build me a globe in Freeform" run (forensics §§2-4)

    private let freeform = StackWindow(pid: 700, bundleId: "com.apple.freeform", ownerName: "Freeform",
                                       bounds: CGRect(x: 3980, y: 19, width: 1000, height: 700))
    private let freeformLibrary = StackWindow(pid: 700, bundleId: "com.apple.freeform", ownerName: "Freeform",
                                              bounds: CGRect(x: 4417, y: 63, width: 326, height: 531), layer: 3)
    private let rexWide = StackWindow(pid: 300, bundleId: "com.superlogical.rex", ownerName: "Rex",
                                      bounds: CGRect(x: 4531, y: -159, width: 2509, height: 1410))
    private let chrome = StackWindow(pid: 800, bundleId: "com.google.Chrome", ownerName: "Google Chrome",
                                     bounds: CGRect(x: 2947, y: -159, width: 1583, height: 1410))
    /// Display "Odyssey G91SD" [1920, -189, 5120, 1440]: menu bar strip and a bottom Dock.
    private let menuBar = StackWindow(pid: 90, bundleId: nil, ownerName: "Window Server",
                                      bounds: CGRect(x: 1920, y: -189, width: 5120, height: 24), layer: 24)
    private let menuExtra = StackWindow(pid: 91, bundleId: "com.apple.controlcenter", ownerName: "Control Center",
                                        bounds: CGRect(x: 6800, y: -189, width: 40, height: 24), layer: 25)
    private let dock = StackWindow(pid: 92, bundleId: "com.apple.dock", ownerName: "Dock",
                                   bounds: CGRect(x: 3600, y: 1180, width: 1800, height: 70), layer: 20)

    private var globeStack: [StackWindow] { [menuExtra, menuBar, dock, freeform, rexWide, chrome] }

    private func globe(_ point: CGPoint, viaElement: Bool = false, focused: Bool = false,
                       windows: [StackWindow]? = nil) -> OcclusionVerdict {
        check(point, windows ?? globeStack, expected: "com.apple.freeform", viaElement: viaElement, focused: focused)
    }

    func testFreeformStrayRawClicksOntoChromeAndRexAreRefused() {
        // Click #4: pixel-space y=94 → (4429, -54), Chrome's "Try ChatGPT".
        XCTAssertEqual(globe(CGPoint(x: 4429, y: -54)), .offTarget(window: chrome))
        // Click #3: (766, 228) → (5161, 139), right of Freeform's edge x=4980, on Rex.
        XCTAssertEqual(globe(CGPoint(x: 5161, y: 139)), .offTarget(window: rexWide))
        // Clicks #6, #7, #9: y=95 → -52 on Rex's top strip.
        for x in [4571.0, 4954, 4534] { XCTAssertEqual(globe(CGPoint(x: x, y: -52)), .offTarget(window: rexWide)) }
        // The model-facing error is actionable and names neither app.
        let msg = OcclusionGuard.offTargetRefusal
        XCTAssertTrue(msg.hasPrefix("off_target: "))
        XCTAssertTrue(msg.contains("0..1000") && msg.contains("focus_app"))
        for name in ["Rex", "Chrome", "Freeform", "ChatGPT"] { XCTAssertFalse(msg.contains(name)) }
    }

    func testFreeformClicksInsideItsWindowsAreAllowed() {
        XCTAssertEqual(globe(CGPoint(x: 4580, y: 230)), .clear) // canvas (click #2's point)
        XCTAssertEqual(globe(CGPoint(x: 4977, y: 28)), .clear) // New Board button, inside the edge
        // Shape-library popover owned by Freeform, overlapping Rex's region.
        XCTAssertEqual(globe(CGPoint(x: 4600, y: 230), windows: [freeformLibrary] + globeStack), .clear)
        XCTAssertEqual(globe(CGPoint(x: 4580, y: 230), viaElement: true, windows: [freeformLibrary] + globeStack), .clear)
    }

    func testMenuBarDockAndDesktopAreAllowed() {
        XCTAssertEqual(globe(CGPoint(x: 2000, y: -180)), .clear) // bare menu bar
        XCTAssertEqual(globe(CGPoint(x: 4429, y: -180)), .clear) // menu bar above Chrome
        XCTAssertEqual(globe(CGPoint(x: 6810, y: -180)), .clear) // Control Center menu extra above Rex
        XCTAssertEqual(globe(CGPoint(x: 4200, y: 1200)), .clear) // Dock above Chrome
        XCTAssertEqual(globe(CGPoint(x: 2100, y: 600)), .clear) // bare desktop left of Chrome
        // A layer-0 system surface (Notification Center widget) is not "another app" either.
        let widget = StackWindow(pid: 93, bundleId: "com.apple.notificationcenterui", ownerName: "Notification Center",
                                 bounds: CGRect(x: 6600, y: 0, width: 400, height: 300))
        XCTAssertEqual(globe(CGPoint(x: 6700, y: 100), windows: [widget] + globeStack), .clear)
    }

    func testFocusAppEarlierInBatchAllowsCrossAppRawClick() {
        XCTAssertEqual(globe(CGPoint(x: 5161, y: 139), focused: true), .clear)
        XCTAssertEqual(globe(CGPoint(x: 4429, y: -54), focused: true), .clear)
        // No expected app (nothing observed) → skipped, never refused.
        XCTAssertEqual(check(CGPoint(x: 5161, y: 139), globeStack, expected: nil), .skipped(.noExpectedApp))
    }

    func testOffTargetRespectsStalenessAndElementSemantics() {
        // Stale list: skipped, not refused (never waits, never guesses).
        XCTAssertEqual(check(CGPoint(x: 5161, y: 139), globeStack, expected: "com.apple.freeform", ageMs: 300), .skipped(.stale))
        // An element of Freeform resolving onto Rex is an occlusion, not off-target (unchanged R3 behaviour).
        XCTAssertEqual(globe(CGPoint(x: 5161, y: 139), viaElement: true), .occluded(occluder: rexWide))
        // A raw point inside Freeform's window that Rex now covers stays an occlusion.
        XCTAssertEqual(globe(CGPoint(x: 4600, y: 300), windows: [menuBar, rexWide, freeform, chrome]), .occluded(occluder: rexWide))
    }
}
