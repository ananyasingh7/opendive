// ABOUTME: Tests the magic-tag event filter, 12pt physical takeover threshold, physical clicks, and Esc+Esc timing.
// ABOUTME: Timestamps are injected so the 400 ms window is verified deterministically.

import CoreGraphics
import XCTest
@testable import OpenDiveCore

final class TakeoverDetectorTests: XCTestCase {
    private let magic = SyntheticEventTag.magic

    private func move(_ x: CGFloat, _ y: CGFloat, synthetic: Bool = false, t: TimeInterval = 0) -> ObservedInputEvent {
        ObservedInputEvent(kind: .mouseMoved, location: CGPoint(x: x, y: y), userData: synthetic ? magic : 0, timestamp: t)
    }

    private func esc(at t: TimeInterval, synthetic: Bool = false, repeat isRepeat: Bool = false) -> ObservedInputEvent {
        ObservedInputEvent(kind: .keyDown(keyCode: 53, isAutorepeat: isRepeat), location: .zero, userData: synthetic ? magic : 0, timestamp: t)
    }

    private func armed() -> TakeoverDetector {
        let d = TakeoverDetector()
        d.mouseTakeoverArmed = true
        d.killArmed = true
        return d
    }

    // MARK: Magic tag

    func testMagicValueSpellsOPENDIVE() {
        XCTAssertEqual(SyntheticEventTag.magic, 0x4F50454E44495645)
        let bytes = withUnsafeBytes(of: SyntheticEventTag.magic.bigEndian, Array.init)
        XCTAssertEqual(String(bytes: bytes, encoding: .ascii), "OPENDIVE")
    }

    func testSyntheticEventsNeverTriggerTakeover() {
        let d = armed()
        d.noteSyntheticCursor(at: CGPoint(x: 0, y: 0))
        XCTAssertEqual(d.process(move(500, 500, synthetic: true)), .none)
        let click = ObservedInputEvent(kind: .mouseDown, location: CGPoint(x: 500, y: 500), userData: magic, timestamp: 0)
        XCTAssertEqual(d.process(click), .none)
    }

    func testSyntheticMoveReanchorsJitterReference() {
        let d = armed()
        _ = d.process(move(500, 500, synthetic: true))
        // Physical sample within 12pt of where we put the cursor is jitter.
        XCTAssertEqual(d.process(move(508, 505)), .none)
    }

    // MARK: Mouse takeover

    func testJitterUnderThresholdIgnored() {
        let d = armed()
        d.noteSyntheticCursor(at: CGPoint(x: 100, y: 100))
        XCTAssertEqual(d.process(move(110, 105)), .none) // ~11.2pt
        XCTAssertEqual(d.process(move(112, 100)), .none) // exactly 12pt is not > 12
    }

    func testMoveBeyondThresholdTriggersTakeover() {
        let d = armed()
        d.noteSyntheticCursor(at: CGPoint(x: 100, y: 100))
        XCTAssertEqual(d.process(move(109, 109)), .takeover(.mouseMove)) // ~12.7pt
    }

    func testFirstPhysicalSampleAnchorsWhenNoSyntheticReference() {
        let d = armed()
        XCTAssertEqual(d.process(move(300, 300)), .none)
        XCTAssertEqual(d.process(move(320, 300)), .takeover(.mouseMove))
    }

    func testPhysicalClickTakesOverImmediately() {
        let d = armed()
        let click = ObservedInputEvent(kind: .mouseDown, location: CGPoint(x: 1, y: 1), userData: 0, timestamp: 0)
        XCTAssertEqual(d.process(click), .takeover(.mouseClick))
    }

    func testNothingHappensWhenDisarmed() {
        let d = TakeoverDetector()
        XCTAssertEqual(d.process(move(0, 0)), .none)
        XCTAssertEqual(d.process(move(900, 900)), .none)
        XCTAssertEqual(d.process(ObservedInputEvent(kind: .mouseDown, location: .zero, userData: 0, timestamp: 0)), .none)
        XCTAssertEqual(d.process(esc(at: 0)), .none)
        XCTAssertEqual(d.process(esc(at: 0.1)), .none)
    }

    func testDisarmClearsAnchor() {
        let d = armed()
        d.noteSyntheticCursor(at: .zero)
        d.mouseTakeoverArmed = false
        d.mouseTakeoverArmed = true
        // No stale anchor at (0,0): the first sample re-anchors instead of triggering.
        XCTAssertEqual(d.process(move(800, 800)), .none)
    }

    func testArmingFollowsSessionStates() {
        XCTAssertTrue(SessionState.acting.armsMouseTakeover)
        XCTAssertFalse(SessionState.thinking.armsMouseTakeover, "moving the mouse while the model plans must not pause")
        XCTAssertFalse(SessionState.countdownBuffer.armsMouseTakeover)
        XCTAssertFalse(SessionState.listening.armsMouseTakeover)
        XCTAssertFalse(SessionState.guiding.armsMouseTakeover)
        XCTAssertFalse(SessionState.pausedUserTakeover.armsMouseTakeover)
    }

    // MARK: Double Esc

    func testDoubleEscWithin400msKills() {
        let d = armed()
        XCTAssertEqual(d.process(esc(at: 10.000)), .none)
        XCTAssertEqual(d.process(esc(at: 10.399)), .emergencyKill)
    }

    func testExactly400msStillKills() {
        let d = armed()
        _ = d.process(esc(at: 1.0))
        XCTAssertEqual(d.process(esc(at: 1.4)), .emergencyKill)
    }

    func testSlowDoubleEscDoesNotKillButRestartsWindow() {
        let d = armed()
        _ = d.process(esc(at: 1.0))
        XCTAssertEqual(d.process(esc(at: 1.401)), .none)
        XCTAssertEqual(d.process(esc(at: 1.700)), .emergencyKill)
    }

    func testTripleEscOnlyKillsOnce() {
        let d = armed()
        _ = d.process(esc(at: 0))
        XCTAssertEqual(d.process(esc(at: 0.1)), .emergencyKill)
        XCTAssertEqual(d.process(esc(at: 0.2)), .none, "window resets after a kill")
    }

    func testAutorepeatAndSyntheticEscIgnored() {
        let d = armed()
        _ = d.process(esc(at: 0))
        XCTAssertEqual(d.process(esc(at: 0.05, repeat: true)), .none)
        XCTAssertEqual(d.process(esc(at: 0.1, synthetic: true)), .none)
        XCTAssertEqual(d.process(esc(at: 0.2)), .emergencyKill)
    }

    func testOtherKeysDoNotCount() {
        let d = armed()
        _ = d.process(esc(at: 0))
        let a = ObservedInputEvent(kind: .keyDown(keyCode: 0, isAutorepeat: false), location: .zero, userData: 0, timestamp: 0.1)
        XCTAssertEqual(d.process(a), .none)
        XCTAssertEqual(d.process(esc(at: 0.2)), .emergencyKill)
    }

    func testClockGoingBackwardsDoesNotKill() {
        let d = armed()
        _ = d.process(esc(at: 5))
        XCTAssertEqual(d.process(esc(at: 4.9)), .none)
    }
}

final class OwnUITakeoverTests: XCTestCase {
    private func event(_ kind: ObservedInputEvent.Kind, _ x: CGFloat, _ y: CGFloat, own: Bool) -> ObservedInputEvent {
        ObservedInputEvent(kind: kind, location: CGPoint(x: x, y: y), userData: 0, timestamp: 1, insideOwnUI: own)
    }

    func testClickingOwnPillNeverTakesOver() {
        let detector = TakeoverDetector()
        detector.mouseTakeoverArmed = true
        XCTAssertEqual(detector.process(event(.mouseDown, 500, 900, own: true)), .none)
        XCTAssertEqual(detector.process(event(.mouseMoved, 560, 900, own: true)), .none, "hovering across the pill")
        XCTAssertEqual(detector.process(event(.mouseDown, 500, 900, own: false)), .takeover(.mouseClick))
    }

    func testLeavingOwnUIMeasuresFromExitPoint() {
        let detector = TakeoverDetector()
        detector.mouseTakeoverArmed = true
        detector.noteSyntheticCursor(at: CGPoint(x: 0, y: 0))
        XCTAssertEqual(detector.process(event(.mouseMoved, 400, 880, own: true)), .none)
        XCTAssertEqual(detector.process(event(.mouseMoved, 405, 875, own: false)), .none, "7 pt from exit point")
        XCTAssertEqual(detector.process(event(.mouseMoved, 430, 860, own: false)), .takeover(.mouseMove))
    }

    func testEscEscStillKillsOverOwnUI() {
        let detector = TakeoverDetector()
        detector.killArmed = true
        var first = event(.keyDown(keyCode: 53, isAutorepeat: false), 0, 0, own: true)
        XCTAssertEqual(detector.process(first), .none)
        first.timestamp = 1.2
        XCTAssertEqual(detector.process(first), .emergencyKill)
    }
}
