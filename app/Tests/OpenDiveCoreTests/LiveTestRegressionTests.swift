// ABOUTME: Regression tests for the 2026-12-14 live test on a 4-display Mac with AirPods: negative-origin multi-monitor
// ABOUTME: mapping + ultrawide capture viewport, TTS echo gating without AEC, and the "working" caption/status labels.

import CoreGraphics
import Foundation
import XCTest
@testable import OpenDiveCore

/// The user's real layout (CGDisplayBounds, Quartz global, top-left origin).
private enum Layout {
    static let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)            // id 2
    static let upper = CGRect(x: 3443, y: -1629, width: 2560, height: 1440)     // id 3
    static let portrait = CGRect(x: 7040, y: -872, width: 1440, height: 2560)   // id 4
    static let ultrawide = CGRect(x: 1920, y: -189, width: 5120, height: 1440)  // id 5
    static let all = [main, upper, portrait, ultrawide]
    /// Calendar's main window as measured live via CGWindowList.
    static let calendar = CGRect(x: 2625, y: 116, width: 1217, height: 768)
}

final class MultiMonitorMappingTests: XCTestCase {
    func testNormalizedToGlobalOnNegativeOriginDisplays() {
        let ultra = CoordinateMapper(displayBounds: Layout.ultrawide)
        let p = ultra.globalPoint(nx: 176, ny: 274)
        XCTAssertEqual(p.x, 1920 + 0.176 * 5120, accuracy: 0.01)
        XCTAssertEqual(p.y, -189 + 0.274 * 1440, accuracy: 0.01)

        let upper = CoordinateMapper(displayBounds: Layout.upper)
        XCTAssertEqual(upper.globalPoint(nx: 500, ny: 500), CGPoint(x: 4723, y: -909))
        XCTAssertEqual(upper.globalPoint(nx: 0, ny: 0), CGPoint(x: 3443, y: -1629))
        XCTAssertEqual(upper.globalPoint(nx: 1000, ny: 1000), CGPoint(x: 6002, y: -190), "stays on the display")

        let portrait = CoordinateMapper(displayBounds: Layout.portrait)
        XCTAssertEqual(portrait.globalPoint(nx: 250, ny: 750), CGPoint(x: 7400, y: 1048))
    }

    func testGlobalNormalizedRoundTripOnEveryDisplay() {
        for display in Layout.all {
            let mapper = CoordinateMapper(displayBounds: display)
            for (nx, ny) in [(0, 0), (123, 877), (500, 500), (999, 1)] {
                let g = mapper.globalPoint(nx: Double(nx), ny: Double(ny))
                let back = mapper.normalized(g)
                XCTAssertEqual(back.x, nx, accuracy: 1, "\(display)")
                XCTAssertEqual(back.y, ny, accuracy: 1, "\(display)")
            }
        }
    }

    func testAXElementBoundsRoundTripToItsGlobalCenter() throws {
        // An AX element on the upper display (negative Y): AX frame → normalized bounds → click center → same element.
        let mapper = CoordinateMapper(displayBounds: Layout.upper)
        let button = CGRect(x: 4100, y: -1200, width: 80, height: 24)
        let b = try XCTUnwrap(mapper.normalizedBounds(button))
        let center = mapper.globalPoint(nx: Double(b[0] + b[2]) / 2, ny: Double(b[1] + b[3]) / 2)
        XCTAssertTrue(button.insetBy(dx: -3, dy: -3).contains(center), "\(center) not on \(button)")
        // Off-display elements are not reported at all.
        XCTAssertNil(mapper.normalizedBounds(CGRect(x: 100, y: 100, width: 50, height: 20)))
    }

    func testCalendarWindowBelongsToTheUltrawide() {
        XCTAssertEqual(CaptureViewport.bestDisplayIndex(for: Layout.calendar, displays: Layout.all), 3)
        // A window straddling main + ultrawide goes to the display holding most of it.
        let straddling = CGRect(x: 1700, y: 300, width: 900, height: 400)
        XCTAssertEqual(CaptureViewport.bestDisplayIndex(for: straddling, displays: Layout.all), 3)
        XCTAssertNil(CaptureViewport.bestDisplayIndex(for: CGRect(x: -5000, y: 0, width: 10, height: 10), displays: Layout.all))
    }
}

final class CaptureViewportTests: XCTestCase {
    func testNormalDisplaysAreCapturedWhole() {
        for display in [Layout.main, Layout.upper, Layout.portrait] {
            XCTAssertEqual(CaptureViewport.region(display: display, focusWindow: Layout.calendar, previous: nil), display)
        }
    }

    func testUltrawideGets16x9ViewportAroundFrontmostWindow() {
        let region = CaptureViewport.region(display: Layout.ultrawide, focusWindow: Layout.calendar, previous: nil)
        XCTAssertEqual(region.width, 2560)
        XCTAssertEqual(region.height, 1440)
        XCTAssertEqual(region.minY, -189)
        XCTAssertTrue(region.contains(Layout.calendar))
        XCTAssertTrue(Layout.ultrawide.contains(region))
        XCTAssertEqual(region.midX, Layout.calendar.midX, accuracy: 1)
    }

    func testViewportIsStickyWhileTheWindowStaysInside() {
        let first = CaptureViewport.region(display: Layout.ultrawide, focusWindow: Layout.calendar, previous: nil)
        let nudged = Layout.calendar.offsetBy(dx: 200, dy: 0)
        XCTAssertEqual(CaptureViewport.region(display: Layout.ultrawide, focusWindow: nudged, previous: first), first)
        let farRight = CGRect(x: 6500, y: 0, width: 500, height: 400)
        let moved = CaptureViewport.region(display: Layout.ultrawide, focusWindow: farRight, previous: first)
        XCTAssertEqual(moved.maxX, Layout.ultrawide.maxX, "clamped to the display edge")
        XCTAssertTrue(moved.contains(farRight))
    }

    func testWideWindowWidensViewportAndNoWindowKeepsPreviousOrWhole() {
        let wide = CGRect(x: 2000, y: 0, width: 4000, height: 900)
        let region = CaptureViewport.region(display: Layout.ultrawide, focusWindow: wide, previous: nil)
        XCTAssertTrue(region.contains(wide))
        XCTAssertEqual(CaptureViewport.region(display: Layout.ultrawide, focusWindow: nil, previous: nil), Layout.ultrawide)
        let prior = CGRect(x: 2000, y: -189, width: 2560, height: 1440)
        XCTAssertEqual(CaptureViewport.region(display: Layout.ultrawide, focusWindow: nil, previous: prior), prior)
    }

    func testViewportMappingClicksAndOverlay() throws {
        let region = CaptureViewport.region(display: Layout.ultrawide, focusWindow: Layout.calendar, previous: nil)
        let mapper = CoordinateMapper(displayBounds: region, surfaceBounds: Layout.ultrawide)
        // The model's (500,500) is the centre of the viewport it saw, not of the 5120 px display.
        let center = mapper.globalPoint(nx: 500, ny: 500)
        XCTAssertEqual(center.x, region.midX, accuracy: 0.5)
        XCTAssertEqual(center.y, region.midY, accuracy: 0.5)
        // Overlay draws on the whole-display surface, offset by the viewport origin.
        let local = mapper.localPoint(nx: 0, ny: 0)
        XCTAssertEqual(local, CGPoint(x: region.minX - Layout.ultrawide.minX, y: 0))
        XCTAssertEqual(mapper.surfaceLocal(center), CGPoint(x: center.x - 1920, y: center.y + 189))
        // AX element inside Calendar → normalized in the viewport → back to its global centre.
        let cell = CGRect(x: 3000, y: 500, width: 160, height: 110)
        let b = try XCTUnwrap(mapper.normalizedBounds(cell))
        let hit = mapper.globalPoint(nx: Double(b[0] + b[2]) / 2, ny: Double(b[1] + b[3]) / 2)
        XCTAssertTrue(cell.insetBy(dx: -2, dy: -2).contains(hit))
    }

    func testPixelCropScalesWithBackingResolution() {
        let region = CGRect(x: 1954, y: -189, width: 2560, height: 1440)
        XCTAssertEqual(CaptureViewport.pixelCrop(region: region, display: Layout.ultrawide, pixelSize: CGSize(width: 5120, height: 1440)),
                       CGRect(x: 34, y: 0, width: 2560, height: 1440))
        XCTAssertEqual(CaptureViewport.pixelCrop(region: region, display: Layout.ultrawide, pixelSize: CGSize(width: 10240, height: 2880)),
                       CGRect(x: 68, y: 0, width: 5120, height: 2880))
        XCTAssertEqual(CaptureViewport.pixelCrop(region: Layout.main, display: Layout.main, pixelSize: CGSize(width: 1920, height: 1080)),
                       CGRect(x: 0, y: 0, width: 1920, height: 1080))
    }
}

final class TTSEchoGateTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 1_000_000)
    private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    func testGatesFromScheduleUntilPlaybackDrainPlusTail() {
        var gate = TTSEchoGate()
        XCTAssertFalse(gate.isGating(at: t0))
        let e1 = gate.scheduled(duration: 0.2, at: t0)
        let e2 = gate.scheduled(duration: 0.2, at: at(0.01))
        XCTAssertTrue(gate.isGating(at: at(0.05)))
        XCTAssertTrue(gate.isPlaying(at: at(0.05)))
        gate.playedBack(epoch: e1, at: at(0.2))
        XCTAssertTrue(gate.isGating(at: at(0.3)), "second buffer still queued")
        gate.playedBack(epoch: e2, at: at(0.4))
        XCTAssertFalse(gate.isPlaying(at: at(0.41)))
        XCTAssertTrue(gate.isGating(at: at(0.65)), "300 ms echo tail")
        XCTAssertFalse(gate.isGating(at: at(0.71)))
    }

    func testNeverGatesWithAEC() {
        var gate = TTSEchoGate()
        gate.aecActive = true
        gate.scheduled(duration: 2, at: t0)
        XCTAssertFalse(gate.isGating(at: at(0.5)), "full duplex barge-in with AEC")
        XCTAssertTrue(gate.isPlaying(at: at(0.5)), "still reports speaking for the UI")
    }

    func testFlushIgnoresStaleCallbacksAndKeepsTail() {
        var gate = TTSEchoGate()
        let old = gate.scheduled(duration: 1, at: t0)
        gate.flushed(at: at(0.3))
        XCTAssertTrue(gate.isGating(at: at(0.5)))
        XCTAssertFalse(gate.isGating(at: at(0.61)))
        let fresh = gate.scheduled(duration: 0.5, at: at(1))
        gate.playedBack(epoch: old, at: at(1.1)) // stale completion from the stopped player
        XCTAssertTrue(gate.isPlaying(at: at(1.2)))
        gate.playedBack(epoch: fresh, at: at(1.5))
        XCTAssertFalse(gate.isPlaying(at: at(1.5)))
    }

    func testFailsOpenWhenCallbacksAreLost() {
        var gate = TTSEchoGate()
        gate.scheduled(duration: 0.4, at: t0)
        gate.scheduled(duration: 0.4, at: t0) // queued back-to-back: expected end 0.8 s
        XCTAssertTrue(gate.isGating(at: at(2.2)))
        XCTAssertFalse(gate.isGating(at: at(2.4)), "expected end + 1.5 s grace")
    }
}

final class WorkingStatusTests: XCTestCase {
    func testLabelsPerTool() {
        func label(_ tool: ActionTool, _ args: ActionArgs) -> String {
            WorkingStatus.label(for: ActionSpec(actionId: "a", tool: tool, args: args))
        }
        XCTAssertEqual(label(.focusApp, ActionArgs(appName: "Calendar")), "Opening Calendar…")
        XCTAssertEqual(label(.mouseClick, ActionArgs(x: 1, y: 1)), "Clicking…")
        XCTAssertEqual(label(.mouseClick, ActionArgs(x: 1, y: 1, clicks: 2)), "Double-clicking…")
        XCTAssertEqual(label(.mouseClick, ActionArgs(x: 1, y: 1, button: "right")), "Right-clicking…")
        XCTAssertEqual(label(.keyPress, ActionArgs(keys: ["cmd", "n"])), "Pressing ⌘N…")
        XCTAssertEqual(label(.keyPress, ActionArgs(keys: ["return"])), "Pressing ↩…")
        XCTAssertEqual(label(.typeText, ActionArgs(text: "Dentist")), "Typing…")
        XCTAssertEqual(label(.wait, ActionArgs(ms: 800)), "Waiting for the screen…")
        XCTAssertEqual(WorkingStatus.prettyKeys("cmd+shift+t"), "⌘⇧T")
    }

    func testCaptionShowsWorkingStatusWithHeardCommand() {
        let t0 = Date(timeIntervalSinceReferenceDate: 5000)
        var tracker = VoiceCaptionTracker()
        tracker.observeTranscript(text: "create an event on the 16th", final: true, at: t0)
        XCTAssertEqual(tracker.caption(at: t0.addingTimeInterval(0.1), state: .listening), .heard("create an event on the 16th"))
        // 9 s of THINKING (live test) keeps both the command and an explicit status visible.
        XCTAssertEqual(tracker.caption(at: t0.addingTimeInterval(9), state: .thinking),
                       .working(status: "Thinking…", heard: "create an event on the 16th"))
        tracker.activity = "Double-clicking…"
        XCTAssertEqual(tracker.caption(at: t0.addingTimeInterval(9.2), state: .acting),
                       .working(status: "Double-clicking…", heard: "create an event on the 16th"))
        tracker.activity = nil
        tracker.assistantSpeaking = true
        XCTAssertEqual(tracker.caption(at: t0.addingTimeInterval(11), state: .listening),
                       .working(status: "Speaking…", heard: "create an event on the 16th"))
        tracker.assistantSpeaking = false
        XCTAssertEqual(tracker.caption(at: t0.addingTimeInterval(11.2), state: .listening), .hidden)
    }

    func testUserPartialWinsOverWorkingStatus() {
        let t0 = Date(timeIntervalSinceReferenceDate: 7000)
        var tracker = VoiceCaptionTracker()
        tracker.observeTranscript(text: "stop that", final: false, at: t0)
        XCTAssertEqual(tracker.caption(at: t0.addingTimeInterval(0.1), state: .acting), .transcribing("stop that"))
    }
}

final class DisplayFollowPolicyTests: XCTestCase {
    private func follow(_ trigger: DisplayFollowTrigger, _ state: SessionState, pinned: Bool = false, speaking: Bool = false,
                        current: UInt32? = 2, front: UInt32? = 5) -> Bool {
        DisplayFollowPolicy.shouldFollow(trigger: trigger, state: state, pinnedByUser: pinned, assistantSpeaking: speaking,
                                         currentDisplay: current, frontmostDisplay: front)
    }

    func testMidTurnFollowAfterFocusAppAndPostActionFrame() {
        // Calendar opened on the ultrawide (id 5) while capturing the main display (id 2).
        XCTAssertTrue(follow(.afterFocusApp, .acting))
        XCTAssertTrue(follow(.postActionFrame, .thinking))
        XCTAssertTrue(follow(.postActionFrame, .acting, speaking: true), "mid-turn switch ignores TTS")
        XCTAssertFalse(follow(.afterFocusApp, .pausedUserTakeover))
        XCTAssertFalse(follow(.afterFocusApp, .idle))
    }

    func testBetweenTurnsOnlyWhileListeningAndSilent() {
        XCTAssertTrue(follow(.betweenTurns, .listening))
        XCTAssertFalse(follow(.betweenTurns, .listening, speaking: true))
        XCTAssertFalse(follow(.betweenTurns, .thinking))
    }

    func testNeverFollowsWhenPinnedSameDisplayOrUnknown() {
        XCTAssertFalse(follow(.afterFocusApp, .acting, pinned: true))
        XCTAssertFalse(follow(.postActionFrame, .acting, front: 2))
        XCTAssertFalse(follow(.postActionFrame, .acting, front: nil))
        XCTAssertTrue(follow(.postActionFrame, .acting, current: nil), "no current display yet")
    }
}
