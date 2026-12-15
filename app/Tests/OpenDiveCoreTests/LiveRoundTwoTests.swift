// ABOUTME: Regression tests for the 18:17 / 20:03 live runs: popover-induced viewport thrashing, pixel crop Y-flip on
// ABOUTME: negative-Y displays, multi-key key_press rejection, and per-character type_text keystroke mapping + pacing.

import CoreGraphics
import Foundation
import XCTest
@testable import OpenDiveCore

private enum Live {
    static let ultrawide = CGRect(x: 1920, y: -189, width: 5120, height: 1440)
    static let upper = CGRect(x: 3443, y: -1629, width: 2560, height: 1440)
    static let main = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    static let displays = [main, upper, ultrawide]
    /// 18:17 OSLog: Calendar's main window, its event popover, and the viewport before the jump.
    static let calendar = CGRect(x: 2840, y: 55, width: 1470, height: 953)
    static let popover = CGRect(x: 4133, y: 218, width: 323, height: 570)
    static let viewportBefore = CGRect(x: 2459, y: -189, width: 2560, height: 1440)
}

final class PopoverViewportTests: XCTestCase {
    func testAnchorIsTheMainWindowNotThePopover() throws {
        // CGWindowList is front-to-back: the popover comes first.
        let split = try XCTUnwrap(CaptureViewport.anchorWindows([Live.popover, Live.calendar], displays: Live.displays))
        XCTAssertEqual(split.anchor, Live.calendar)
        XCTAssertEqual(split.attached, [Live.popover])
    }

    func testPopoverInsideViewportNeverPans() {
        let region = CaptureViewport.region(display: Live.ultrawide, anchor: Live.calendar, attached: [Live.popover],
                                            previous: Live.viewportBefore)
        XCTAssertEqual(region, Live.viewportBefore, "the old code jumped 556 px right to x=3015 here")
        // Popover closes, reopens, repeats: no ping-pong.
        var previous = region
        for attached in [[], [Live.popover], [], [Live.popover]] {
            previous = CaptureViewport.region(display: Live.ultrawide, anchor: Live.calendar, attached: attached, previous: previous)
            XCTAssertEqual(previous, Live.viewportBefore)
        }
    }

    func testPopoverPokingPastTheEdgeShiftsMinimallyAndKeepsTheMainWindow() {
        let poking = CGRect(x: 4900, y: 218, width: 323, height: 570) // maxX 5223 > viewport maxX 5019
        let region = CaptureViewport.region(display: Live.ultrawide, anchor: Live.calendar, attached: [poking],
                                            previous: Live.viewportBefore)
        XCTAssertTrue(region.contains(Live.calendar))
        XCTAssertTrue(region.contains(poking))
        XCTAssertEqual(region.width, Live.viewportBefore.width)
        XCTAssertEqual(region.minX - Live.viewportBefore.minX, 244, "5223 + 40 margin - 5019")
    }

    func testPopoverThatDoesNotFitLosesToTheMainWindow() {
        let wideMain = CGRect(x: 2000, y: 55, width: 2400, height: 900)
        let farPopover = CGRect(x: 4600, y: 218, width: 323, height: 570)
        let region = CaptureViewport.region(display: Live.ultrawide, anchor: wideMain, attached: [farPopover], previous: nil)
        XCTAssertTrue(region.contains(wideMain))
        XCTAssertTrue(Live.ultrawide.contains(region))
    }

    func testFirstFrameFramesMainWindowAndPopoverTogether() {
        let region = CaptureViewport.region(display: Live.ultrawide, anchor: Live.calendar, attached: [Live.popover], previous: nil)
        XCTAssertTrue(region.contains(Live.calendar.union(Live.popover)))
        XCTAssertEqual(region.size, CGSize(width: 2560, height: 1440))
    }

    func testFarAwayWindowOfAnotherDisplayIsNotAttached() throws {
        let other = CGRect(x: 3500, y: -1500, width: 400, height: 300) // on the upper display
        let split = try XCTUnwrap(CaptureViewport.anchorWindows([Live.popover, other, Live.calendar], displays: Live.displays))
        XCTAssertEqual(split.anchor, Live.calendar)
        XCTAssertEqual(split.attached, [Live.popover])
    }
}

final class PixelCropAlignmentTests: XCTestCase {
    func testViewportCropOnNegativeYUltrawideAtScale1And2() {
        for scale in [CGFloat(1), 2] {
            let pixels = CGSize(width: Live.ultrawide.width * scale, height: Live.ultrawide.height * scale)
            let crop = CaptureViewport.pixelCrop(region: Live.viewportBefore, display: Live.ultrawide, pixelSize: pixels)
            XCTAssertEqual(crop, CGRect(x: 539 * scale, y: 0, width: 2560 * scale, height: 1440 * scale))
            let ci = CaptureViewport.bottomLeftCrop(crop, pixelHeight: pixels.height)
            XCTAssertEqual(ci, crop, "full-height crop: the flip is the identity")
        }
    }

    func testPartialCropFlipAndRoundTripHaveZeroOffset() {
        // A region inside the upper display (negative Y), not full height, so the Y-flip actually matters.
        let region = CGRect(x: Live.upper.minX + 100, y: Live.upper.minY + 200, width: 800, height: 600)
        let scale: CGFloat = 2
        let pixels = CGSize(width: Live.upper.width * scale, height: Live.upper.height * scale)
        let crop = CaptureViewport.pixelCrop(region: region, display: Live.upper, pixelSize: pixels)
        XCTAssertEqual(crop, CGRect(x: 200, y: 400, width: 1600, height: 1200))
        let ci = CaptureViewport.bottomLeftCrop(crop, pixelHeight: pixels.height)
        XCTAssertEqual(ci, CGRect(x: 200, y: 2880 - 1600, width: 1600, height: 1200))

        let mapper = CoordinateMapper(displayBounds: region, surfaceBounds: Live.upper)
        for (nx, ny) in [(0.0, 0.0), (500.0, 500.0), (250.0, 750.0), (990.0, 990.0)] {
            let global = mapper.globalPoint(nx: nx, ny: ny)
            // Source pixel (top-left) of that global point, then its position inside the crop.
            let sourcePixel = CGPoint(x: (global.x - Live.upper.minX) * scale, y: (global.y - Live.upper.minY) * scale)
            let inCrop = CGPoint(x: sourcePixel.x - crop.minX, y: sourcePixel.y - crop.minY)
            XCTAssertEqual(inCrop.x / crop.width * 1000, nx, accuracy: 0.001)
            XCTAssertEqual(inCrop.y / crop.height * 1000, ny, accuracy: 0.001)
            // The same pixel in Core Image space lands at the mirrored row of the bottom-left crop.
            let ciY = pixels.height - sourcePixel.y
            XCTAssertEqual(ciY - ci.minY, crop.height - inCrop.y, accuracy: 0.001)
            let back = mapper.normalized(global)
            XCTAssertEqual(Double(back.x), nx, accuracy: 0.5)
            XCTAssertEqual(Double(back.y), ny, accuracy: 0.5)
        }
    }
}

final class KeyChordSafetyTests: XCTestCase {
    func testMultipleNonModifierKeysAreRejected() {
        for keys in [["right+right+right+right+down+down+down"], ["right", "down"], ["cmd", "a", "b"], ["a+a"]] {
            XCTAssertThrowsError(try KeyMap.chord(keys), "\(keys)") { error in
                guard case KeyMapError.multipleKeys = error else { return XCTFail("\(error)") }
                XCTAssertTrue("\(error)".contains("Multiple non-modifier keys in one key_press"))
                XCTAssertTrue("\(error)".contains("use repeat"))
            }
        }
    }

    func testSingleKeyChordsStillWork() throws {
        XCTAssertEqual(try KeyMap.chord(["cmd", "shift", "t"]), KeyChord(keyCode: 17, modifiers: [.command, .shift]))
        XCTAssertEqual(try KeyMap.chord(["cmd++"]), KeyChord(keyCode: 24, modifiers: .command))
        XCTAssertEqual(try KeyMap.chord(["right"]), KeyChord(keyCode: 124, modifiers: []))
        XCTAssertEqual(try KeyMap.chord(["cmd"]), KeyChord(keyCode: nil, modifiers: .command))
    }
}

final class KeyTypingTests: XCTestCase {
    func testAsciiMapsToRealKeyCodesWithShift() {
        let expected: [(Character, UInt16, Bool)] = [
            ("a", 0, false), ("A", 0, true), ("z", 6, false), ("Q", 12, true), ("1", 18, false), ("!", 18, true),
            ("@", 19, true), ("0", 29, false), (")", 29, true), ("-", 27, false), ("_", 27, true), ("=", 24, false),
            ("+", 24, true), ("/", 44, false), ("?", 44, true), (";", 41, false), (":", 41, true), ("'", 39, false),
            ("\"", 39, true), ("`", 50, false), ("~", 50, true), ("\\", 42, false), ("|", 42, true), ("[", 33, false),
            ("{", 33, true), (",", 43, false), ("<", 43, true), (".", 47, false), (">", 47, true), (" ", 49, false),
        ]
        for (character, code, shift) in expected {
            XCTAssertEqual(KeyTyping.stroke(for: character), KeyStroke(keyCode: code, shift: shift, text: String(character)),
                           "\(character)")
        }
    }

    func testNewlineTabAndNonAscii() {
        XCTAssertEqual(KeyTyping.stroke(for: "\n"), KeyStroke(keyCode: 36, shift: true, text: "\r"))
        XCTAssertEqual(KeyTyping.stroke(for: "\t"), KeyStroke(keyCode: 48, shift: false, text: "\t"))
        XCTAssertEqual(KeyTyping.stroke(for: "é"), KeyStroke(keyCode: nil, shift: false, text: "é"))
        XCTAssertEqual(KeyTyping.stroke(for: "🙂"), KeyStroke(keyCode: nil, shift: false, text: "🙂"))
    }

    func testOneKeystrokePerCharacterNeverChunked() {
        let text = "Dinner with Sam at 7pm 🙂!"
        let strokes = KeyTyping.strokes(for: text)
        XCTAssertEqual(strokes.count, text.count)
        XCTAssertEqual(strokes.map(\.text).joined(), text)
        XCTAssertTrue(strokes.allSatisfy { $0.text.count == 1 })
    }

    func testTypingPacingStaysPerKeystroke() {
        // Phase 3: ~7 ms/char Normal, ~4 ms/char Fastest — still one real key-down/up per character with a hold, never
        // the 0-gap 16-char unicode chunks that Calendar/Messages dropped (27 chars "typed" in 10 ms). Verified live:
        // 25- and 78-char samples exact ×3 into NSTextField and Calendar's search field (`--live-selftest`).
        let normal = ExecutionPacing.forSpeed(.normal)
        let fastest = ExecutionPacing.forSpeed(.fastest)
        XCTAssertGreaterThan(normal.keyHold, 0)
        XCTAssertGreaterThan(fastest.keyHold, 0)
        XCTAssertGreaterThan(fastest.keystrokeDelay, 0)
        XCTAssertEqual(normal.keyHold + normal.keystrokeDelay, 0.006, accuracy: 0.0021)
        XCTAssertEqual(fastest.keyHold + fastest.keystrokeDelay, 0.0027, accuracy: 0.0011)
        XCTAssertGreaterThanOrEqual(normal.preSubmitDelay, 0.020)
    }
}
