// ABOUTME: Round 3 surgical fixes: focus_app refuses OpenDive itself (self-reopen stopped freeform-clock in 23 ms), reopen
// ABOUTME: events are attributed (self / Dock / other), and takeover decisions carry forensics without changing detection.

import CoreGraphics
import Foundation
import XCTest
@testable import OpenDiveCore

final class SelfFocusTests: XCTestCase {
    func testQueriesNamingOpenDiveAreRefused() {
        for query in ["OpenDive", "opendive", "OpenDive.app", "the OpenDive app", "\"OpenDive\"", "com.opendive.app", " OPENDIVE "] {
            XCTAssertTrue(SelfFocusPolicy.queryNamesSelf(query, ownName: "OpenDive", ownBundleId: "com.opendive.app"), query)
        }
        // A renamed dev build is still itself.
        XCTAssertTrue(SelfFocusPolicy.queryNamesSelf("OpenDive Dev", ownName: "OpenDive Dev", ownBundleId: "dev.opendive.test"))
        for query in ["Freeform", "Open", "OpenDiveDocs", "Calendar", "com.apple.freeform", ""] {
            XCTAssertFalse(SelfFocusPolicy.queryNamesSelf(query, ownName: "OpenDive", ownBundleId: "com.opendive.app"), query)
        }
    }

    func testResolvedBundleIsComparedByIdAndPath() {
        let own = "/Users/x/opendive/app/build/OpenDive.app"
        XCTAssertTrue(SelfFocusPolicy.resolvedIsSelf(bundleId: "COM.OPENDIVE.APP", path: "/Applications/Other.app",
                                                     ownBundleId: "com.opendive.app", ownPath: own))
        XCTAssertTrue(SelfFocusPolicy.resolvedIsSelf(bundleId: nil, path: own + "/", ownBundleId: "com.opendive.app", ownPath: own))
        XCTAssertTrue(SelfFocusPolicy.resolvedIsSelf(bundleId: "com.opendive.app", path: nil, ownBundleId: nil, ownPath: nil),
                      "known id even when Bundle.main has none (tests, swift run)")
        XCTAssertFalse(SelfFocusPolicy.resolvedIsSelf(bundleId: "com.apple.freeform", path: "/System/Applications/Freeform.app",
                                                      ownBundleId: "com.opendive.app", ownPath: own))
        XCTAssertEqual(SelfFocusPolicy.refusal, "Refused: cannot focus OpenDive itself; focus the target app instead")
    }
}

final class ReopenAttributionTests: XCTestCase {
    func testSelfReopenNeverToggles() {
        XCTAssertEqual(ReopenPolicy.decide(senderPid: 4242, ownPid: 4242, senderBundleId: "com.opendive.app"), .ignoreSelf)
        XCTAssertEqual(ReopenPolicy.decide(senderPid: 300, ownPid: 4242, senderBundleId: "com.apple.dock"), .toggle(.dock))
        XCTAssertEqual(ReopenPolicy.decide(senderPid: 301, ownPid: 4242, senderBundleId: "com.apple.finder"), .toggle(.reopen))
        XCTAssertEqual(ReopenPolicy.decide(senderPid: nil, ownPid: 4242, senderBundleId: nil), .toggle(.dock))
        XCTAssertTrue(SessionTrigger.allCases.map(\.rawValue).contains("reopen"))
        XCTAssertEqual(Set(SessionTrigger.allCases.map(\.rawValue)), ["hotkey", "menu", "orb", "dock", "text", "reopen"])
    }
}

final class TakeoverForensicsTests: XCTestCase {
    func testDistanceToSegment() {
        let a = CGPoint(x: 0, y: 0), b = CGPoint(x: 100, y: 0)
        XCTAssertEqual(TakeoverForensics.distance(from: CGPoint(x: 50, y: 11), toSegment: a, b), 11)
        XCTAssertEqual(TakeoverForensics.distance(from: CGPoint(x: -3, y: 4), toSegment: a, b), 5, "before the start")
        XCTAssertEqual(TakeoverForensics.distance(from: CGPoint(x: 103, y: 4), toSegment: a, b), 5, "past the end")
        XCTAssertEqual(TakeoverForensics.distance(from: CGPoint(x: 3, y: 4), toSegment: a, a), 5, "zero-length path")
    }

    /// aligned-shapes 03:43:53.816: a move at (4220.1, 340) during the glide to Insert Shape (4269, 351), ~11 pt off.
    func testAlignedShapesPhantomRecord() {
        let path = SyntheticPath(from: CGPoint(x: 4100, y: 351), to: CGPoint(x: 4269, y: 351), startedAt: 100.0)
        let r = TakeoverForensics.record(location: CGPoint(x: 4220.1, y: 340), userData: 0, sourcePid: 0, ownPid: 777,
                                         sourceStateId: 1, delta: CGVector(dx: -2, dy: -11), anchor: CGPoint(x: 4207, y: 351),
                                         path: path, lastSyntheticAt: 100.02, now: 100.031)
        XCTAssertEqual(r["magic_tag"], .bool(false))
        XCTAssertEqual(r["user_data"], .null)
        XCTAssertEqual(r["event_source_state"], .string("hid_system"))
        XCTAssertEqual(r["source_is_self"], .bool(false))
        XCTAssertEqual(r["distance_from_path"], .number(11))
        XCTAssertEqual(r["distance_from_anchor"], .number(17.1))
        XCTAssertEqual(r["ms_since_synthetic"], .number(11))
        XCTAssertEqual(r["delta"], .array([.number(-2), .number(-11)]))
        guard case .object(let p)? = r["active_synthetic_path"] else { return XCTFail("path missing") }
        XCTAssertEqual(p["age_ms"], .number(31))
    }

    func testOwnUntaggedEventIsIdentifiable() {
        let r = TakeoverForensics.record(location: .zero, userData: 0x1234, sourcePid: 777, ownPid: 777, sourceStateId: 0,
                                         delta: .zero, anchor: nil, path: nil, lastSyntheticAt: nil, now: 1)
        XCTAssertEqual(r["source_is_self"], .bool(true), "posted by OpenDive but without the magic tag")
        XCTAssertEqual(r["user_data"], .string("0x1234"))
        XCTAssertEqual(r["event_source_state"], .string("combined_session"))
        XCTAssertEqual(r["active_synthetic_path"], .null)
        XCTAssertEqual(r["distance_from_anchor"], .null)
        XCTAssertEqual(TakeoverForensics.sourceStateName(-1), "private")
    }

    /// Diagnostics must not change detection: a real >12 pt physical move still takes over; Esc×2 still kills.
    func testDetectionIsUnchanged() {
        let detector = TakeoverDetector()
        detector.mouseTakeoverArmed = true
        detector.killArmed = true
        detector.noteSyntheticCursor(at: CGPoint(x: 100, y: 100))
        XCTAssertEqual(detector.referencePoint, CGPoint(x: 100, y: 100))
        func move(_ p: CGPoint, synthetic: Bool = false) -> TakeoverDecision {
            detector.process(ObservedInputEvent(kind: .mouseMoved, location: p, userData: synthetic ? SyntheticEventTag.magic : 0,
                                                timestamp: 1, insideOwnUI: false))
        }
        XCTAssertEqual(move(CGPoint(x: 300, y: 100), synthetic: true), .none, "tagged glide never counts")
        XCTAssertEqual(move(CGPoint(x: 305, y: 108)), .none, "9.4 pt jitter")
        XCTAssertEqual(move(CGPoint(x: 300, y: 113)), .takeover(.mouseMove), "13 pt physical move")
        func esc(_ t: TimeInterval) -> TakeoverDecision {
            detector.process(ObservedInputEvent(kind: .keyDown(keyCode: 53, isAutorepeat: false), location: .zero, userData: 0,
                                                timestamp: t, insideOwnUI: false))
        }
        XCTAssertEqual(esc(10), .none)
        XCTAssertEqual(esc(10.3), .emergencyKill)
    }
}
