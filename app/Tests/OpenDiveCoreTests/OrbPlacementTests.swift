// ABOUTME: v0.0.2 orb position tests: persisted per-display anchors, clamping only when off-screen, and zero snap-back of
// ABOUTME: the orb across session states, action triggers, captions and the control popover.

import CoreGraphics
import Foundation
import OpenDiveCore
import XCTest

final class OrbPlacementTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    // Main 1920×1080 at origin (menu bar 25, Dock 70) + an external 2560×1440 to the right.
    private let main = OrbScreen(key: "MAIN", frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
                                 visibleFrame: CGRect(x: 0, y: 70, width: 1920, height: 985))
    private let external = OrbScreen(key: "EXT", frame: CGRect(x: 1920, y: 0, width: 2560, height: 1440),
                                     visibleFrame: CGRect(x: 1920, y: 0, width: 2560, height: 1415))

    override func setUp() {
        super.setUp()
        suiteName = "opendive.tests.orb.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    // MARK: Persistence

    func testDraggedCenterPersistsAndRestoresExactly() {
        let store = OrbAnchorStore(defaults: defaults)
        var book = store.load()
        XCTAssertNil(book.lastDisplayKey)
        let dropped = CGPoint(x: 1890, y: 120) // hugging the right edge of the main display
        book.record(center: dropped, screens: [main, external])
        store.save(book)

        let reloaded = OrbAnchorStore(defaults: defaults).load()
        XCTAssertEqual(reloaded.lastDisplayKey, "MAIN")
        let center = OrbGeometry.resolveCenter(book: reloaded, screens: [main, external], defaultScreen: main)
        XCTAssertEqual(center, dropped, "an on-screen position must be restored exactly, with no clamping toward center")
    }

    func testNoSavedPositionUsesBottomCenterDefault() {
        let center = OrbGeometry.resolveCenter(book: OrbAnchorBook(), screens: [main], defaultScreen: main)
        XCTAssertEqual(center.x, main.visibleFrame.midX)
        XCTAssertGreaterThan(center.y - OrbGeometry.orbRadius, main.visibleFrame.minY)
    }

    func testPerDisplayAnchorsSurviveUndockAndRedock() {
        var book = OrbAnchorBook()
        book.record(center: CGPoint(x: 300, y: 900), screens: [main, external])
        book.record(center: CGPoint(x: 4300, y: 1300), screens: [main, external])
        XCTAssertEqual(book.lastDisplayKey, "EXT")

        // External unplugged: fall back to the spot the user chose on the main display, not to the screen center.
        XCTAssertEqual(OrbGeometry.resolveCenter(book: book, screens: [main], defaultScreen: main), CGPoint(x: 300, y: 900))
        // Plugged back in: back on the external, at the exact spot.
        XCTAssertEqual(OrbGeometry.resolveCenter(book: book, screens: [main, external], defaultScreen: main), CGPoint(x: 4300, y: 1300))
    }

    func testClampsOnlyWhenOffEveryScreen() {
        var book = OrbAnchorBook()
        book.record(center: CGPoint(x: 4300, y: 1300), screens: [main, external])
        // Only external known; it's gone and no anchor exists for main → clamp onto main's visible frame.
        let center = OrbGeometry.resolveCenter(book: book, screens: [main], defaultScreen: main)
        let disc = CGRect(x: center.x - OrbGeometry.orbRadius, y: center.y - OrbGeometry.orbRadius,
                          width: OrbGeometry.orbDiameter, height: OrbGeometry.orbDiameter)
        XCTAssertTrue(main.visibleFrame.contains(disc), "a lost orb is pulled fully on screen: \(center)")
    }

    func testRearrangedDisplayKeepsRelativeSpot() {
        var book = OrbAnchorBook()
        book.record(center: CGPoint(x: 1920 + 2560 * 0.25, y: 1440 * 0.75), screens: [main, external])
        // User moves the external to the left of the main display in System Settings.
        let moved = OrbScreen(key: "EXT", frame: CGRect(x: -2560, y: 0, width: 2560, height: 1440),
                              visibleFrame: CGRect(x: -2560, y: 0, width: 2560, height: 1415))
        let center = OrbGeometry.resolveCenter(book: book, screens: [main, moved], defaultScreen: main)
        XCTAssertEqual(center.x, -2560 + 2560 * 0.25, accuracy: 0.001)
        XCTAssertEqual(center.y, 1440 * 0.75, accuracy: 0.001)
    }

    func testRuntimeScreenChangeLeavesOnScreenOrbAlone() {
        var book = OrbAnchorBook()
        let spot = CGPoint(x: 40, y: 100)
        book.record(center: spot, screens: [main, external])
        // Resolution/arrangement notification while the orb is visible: no move at all.
        XCTAssertNil(OrbGeometry.relocationIfOffScreen(center: spot, book: book, screens: [main, external], defaultScreen: main))
        XCTAssertNil(OrbGeometry.relocationIfOffScreen(center: spot, book: book, screens: [main], defaultScreen: main))
        // Orb was on the external, which vanished → it must be rescued.
        let lost = CGPoint(x: 4000, y: 700)
        var extBook = OrbAnchorBook()
        extBook.record(center: lost, screens: [main, external])
        let rescued = OrbGeometry.relocationIfOffScreen(center: lost, book: extBook, screens: [main], defaultScreen: main)
        XCTAssertNotNil(rescued)
        XCTAssertTrue(main.frame.contains(rescued!))
    }

    // MARK: Zero snap-back

    /// The user parks the orb at the screen edge; every UI change that used to re-fit the old pill panel (state
    /// transitions, action triggers → "working" caption, notices, popover, drawer) must leave the orb frame untouched.
    func testOrbFrameNeverMovesAcrossStatesCaptionsAndPopover() {
        let parked = [CGPoint(x: 1885, y: 110), CGPoint(x: 38, y: 1040), CGPoint(x: 960, y: 108), CGPoint(x: 4440, y: 40)]
        let captionSizes: [CGSize?] = [nil, CGSize(width: 120, height: 30), CGSize(width: 560, height: 30)]
        let popoverSizes: [CGSize?] = [nil, CGSize(width: 320, height: 210), CGSize(width: 340, height: 470)]
        for center in parked {
            let expected = OrbGeometry.orbFrame(center: center)
            for state in SessionState.allCases {
                for speaking in [false, true] {
                    _ = OrbMood.resolve(state: state, speaking: speaking, reflexActive: state == .acting)
                    for caption in captionSizes {
                        for popover in popoverSizes {
                            let layout = OrbGeometry.layout(center: center, caption: caption, popover: popover, screens: [main, external])
                            XCTAssertEqual(layout.orbFrame, expected, "orb moved at \(center) state=\(state) caption=\(String(describing: caption)) popover=\(String(describing: popover))")
                        }
                    }
                }
            }
        }
    }

    func testFullSessionTimelineKeepsPersistedCenter() {
        let store = OrbAnchorStore(defaults: defaults)
        var book = store.load()
        let userSpot = CGPoint(x: 1880, y: 500)
        book.record(center: userSpot, screens: [main, external])
        store.save(book)

        // Launch → session start → actions → speaking → stop → next session: the center is re-derived each time.
        let timeline: [(SessionState, CGSize?, CGSize?)] = [
            (.idle, nil, nil), (.listening, CGSize(width: 140, height: 30), nil),
            (.thinking, CGSize(width: 520, height: 30), nil), (.acting, CGSize(width: 560, height: 30), nil),
            (.acting, CGSize(width: 560, height: 30), CGSize(width: 320, height: 210)),
            (.listening, CGSize(width: 260, height: 30), nil), (.pausedUserTakeover, nil, CGSize(width: 320, height: 470)),
            (.idle, nil, nil), (.listening, nil, nil),
        ]
        for (state, caption, popover) in timeline {
            let center = OrbGeometry.resolveCenter(book: store.load(), screens: [main, external], defaultScreen: main)
            XCTAssertEqual(center, userSpot, "snap-back in \(state)")
            let layout = OrbGeometry.layout(center: center, caption: caption, popover: popover, screens: [main, external])
            XCTAssertEqual(layout.orbFrame, OrbGeometry.orbFrame(center: userSpot))
        }
    }

    // MARK: Attachments

    func testPopoverFlipsAwayFromScreenEdges() {
        let size = CGSize(width: 320, height: 210)
        // Bottom of the screen → above.
        XCTAssertEqual(OrbGeometry.layout(center: CGPoint(x: 960, y: 120), caption: nil, popover: size, screens: [main]).popoverEdge, .above)
        // Top of the screen → below.
        XCTAssertEqual(OrbGeometry.layout(center: CGPoint(x: 960, y: 1010), caption: nil, popover: size, screens: [main]).popoverEdge, .below)
        // A tall popover beside a vertically centered orb on a short screen → sideways, toward the room.
        let tall = CGSize(width: 320, height: 700)
        XCTAssertEqual(OrbGeometry.layout(center: CGPoint(x: 1870, y: 560), caption: nil, popover: tall, screens: [main]).popoverEdge, .left)
        XCTAssertEqual(OrbGeometry.layout(center: CGPoint(x: 50, y: 560), caption: nil, popover: tall, screens: [main]).popoverEdge, .right)
    }

    func testAttachmentsStayOnScreenAndOffTheSphere() {
        let centers = [CGPoint(x: 1885, y: 110), CGPoint(x: 35, y: 1040), CGPoint(x: 960, y: 560)]
        for center in centers {
            let layout = OrbGeometry.layout(center: center, caption: CGSize(width: 560, height: 30),
                                            popover: CGSize(width: 320, height: 210), screens: [main])
            let disc = CGRect(x: center.x - OrbGeometry.orbRadius, y: center.y - OrbGeometry.orbRadius,
                              width: OrbGeometry.orbDiameter, height: OrbGeometry.orbDiameter)
            for frame in [layout.captionFrame!, layout.popoverFrame!] {
                XCTAssertTrue(main.visibleFrame.contains(frame), "\(frame) off screen for orb at \(center)")
                XCTAssertFalse(frame.intersects(disc), "\(frame) covers the orb at \(center)")
            }
            XCTAssertFalse(layout.captionFrame!.intersects(layout.popoverFrame!), "caption covers the popover for orb at \(center)")
        }
    }

    // MARK: Behaviour

    func testMoodMapping() {
        XCTAssertEqual(OrbMood.resolve(state: .idle, speaking: false, reflexActive: false), .idle)
        XCTAssertEqual(OrbMood.resolve(state: .listening, speaking: false, reflexActive: false), .listening)
        XCTAssertEqual(OrbMood.resolve(state: .listening, speaking: true, reflexActive: false), .speaking)
        XCTAssertEqual(OrbMood.resolve(state: .thinking, speaking: false, reflexActive: false), .thinking)
        XCTAssertEqual(OrbMood.resolve(state: .thinking, speaking: false, reflexActive: true), .acting)
        XCTAssertEqual(OrbMood.resolve(state: .acting, speaking: false, reflexActive: false), .acting)
        XCTAssertEqual(OrbMood.resolve(state: .awaitingConfirmation, speaking: true, reflexActive: false), .alert)
        XCTAssertEqual(OrbMood.resolve(state: .pausedUserTakeover, speaking: false, reflexActive: false), .paused)
    }

    func testClickWhileSpeakingInterruptsOtherwiseTogglesControls() {
        XCTAssertEqual(OrbClickPolicy.intent(speaking: true), .interruptSpeech)
        XCTAssertEqual(OrbClickPolicy.intent(speaking: false), .toggleControls)
        XCTAssertFalse(OrbClickPolicy.isDrag(dx: 1, dy: 2))
        XCTAssertTrue(OrbClickPolicy.isDrag(dx: 3, dy: 1))
    }
}
