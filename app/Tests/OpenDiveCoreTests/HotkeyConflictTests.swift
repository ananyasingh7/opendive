// ABOUTME: Batch 1 hotkey hygiene: the new ⌥⇧Space default, and parsing of ChatGPT / macOS / Raycast / Alfred / Electron
// ABOUTME: shortcut formats into clashes with OpenDive's hotkey (fixtures mirror this Mac's real preferences).

import Foundation
import XCTest
@testable import OpenDiveCore

final class HotkeyConflictTests: XCTestCase {
    /// `defaults read com.openai.chat` on the user's Mac (2026-12-15).
    let chatGPTLauncher = #"{"carbonKeyCode":49,"carbonModifiers":2048}"#
    let chatGPTAttached = #"{"carbonKeyCode":18,"carbonModifiers":2560}"#

    func testNewDefaultIsOptionShiftSpace() {
        XCTAssertEqual(HotkeySpec.default, HotkeySpec(keyCode: 49, carbonModifiers: HotkeySpec.carbonOption | HotkeySpec.carbonShift))
        XCTAssertEqual(HotkeySpec.default.displayString, "⌥ ⇧ + Space")
        XCTAssertEqual(HotkeySpec.legacyDefault.displayString, "⌥ + Space")
        XCTAssertTrue(HotkeySpec.default.isValid)
    }

    func testChatGPTLauncherClashesWithTheOldDefaultOnly() throws {
        let launcher = try XCTUnwrap(HotkeyConflicts.parseKeyboardShortcutsJSON(chatGPTLauncher))
        let attached = try XCTUnwrap(HotkeyConflicts.parseKeyboardShortcutsJSON(chatGPTAttached))
        XCTAssertEqual(launcher.displayString, "⌥ + Space")
        XCTAssertEqual(attached.displayString, "⌥ ⇧ + 1")
        let known = [HotkeyConflict(appName: "ChatGPT", action: "launcher", spec: launcher),
                     HotkeyConflict(appName: "ChatGPT", action: "attached launcher", spec: attached)]
        let clash = HotkeyConflicts.find(.legacyDefault, in: known)
        XCTAssertEqual(clash.map(\.appName), ["ChatGPT"])
        XCTAssertEqual(clash.first?.warning, "⌥ + Space also opens ChatGPT (launcher) — both will respond")
        XCTAssertTrue(HotkeyConflicts.find(.default, in: known).isEmpty)
        XCTAssertNil(HotkeyConflicts.parseKeyboardShortcutsJSON("not json"))
    }

    /// This Mac's `com.apple.symbolichotkeys`: only ⌃Space (60) and ⌃⌥Space (61) use Space, both disabled.
    func testSymbolicHotkeysOnlyEnabledOnesCount() {
        func entry(_ enabled: Bool, _ key: Int, _ flags: Int) -> [String: Any] {
            ["enabled": NSNumber(value: enabled), "value": ["parameters": [NSNumber(value: 32), NSNumber(value: key), NSNumber(value: flags)],
                                                            "type": "standard"]]
        }
        let mac: [String: Any] = ["60": entry(false, 49, 262_144), "61": entry(false, 49, 786_432), "64": entry(true, 49, 1_048_576)]
        let parsed = HotkeyConflicts.parseSymbolicHotkeys(mac)
        XCTAssertEqual(parsed.map(\.action), ["Show Spotlight search"])
        XCTAssertEqual(parsed.first?.spec.displayString, "⌘ + Space")
        XCTAssertTrue(HotkeyConflicts.find(.default, in: parsed).isEmpty)
        XCTAssertTrue(HotkeyConflicts.find(.legacyDefault, in: parsed).isEmpty)

        let enabledInputSource: [String: Any] = ["61": entry(true, 49, 786_432)]
        let ctrlOptSpace = HotkeySpec(keyCode: 49, carbonModifiers: HotkeySpec.carbonControl | HotkeySpec.carbonOption)
        XCTAssertEqual(HotkeyConflicts.find(ctrlOptSpace, in: HotkeyConflicts.parseSymbolicHotkeys(enabledInputSource)).first?.action,
                       "Select next source in Input menu")
        // Malformed entries are skipped, not crashed on.
        XCTAssertTrue(HotkeyConflicts.parseSymbolicHotkeys(["1": "x", "2": ["enabled": true]]).isEmpty)
    }

    func testCocoaFlagsRaycastAlfredAndAccelerators() {
        XCTAssertEqual(HotkeyConflicts.carbon(fromCocoaFlags: 1 << 19 | 1 << 17), HotkeySpec.carbonOption | HotkeySpec.carbonShift)
        XCTAssertEqual(HotkeyConflicts.parseRaycast("Option-49"), .legacyDefault)
        XCTAssertEqual(HotkeyConflicts.parseRaycast("Option-Shift-49"), .default)
        XCTAssertNil(HotkeyConflicts.parseRaycast("Hyper-49"))
        XCTAssertNil(HotkeyConflicts.parseRaycast("49"))
        XCTAssertEqual(HotkeyConflicts.parseAlfred(key: 49, mod: 524_288), .legacyDefault)
        XCTAssertNil(HotkeyConflicts.parseAlfred(key: 49, mod: 0))
        XCTAssertEqual(HotkeyConflicts.parseAccelerator("Alt+Space"), .legacyDefault)
        XCTAssertEqual(HotkeyConflicts.parseAccelerator("Alt+Shift+Space"), .default)
        XCTAssertEqual(HotkeyConflicts.parseAccelerator("CommandOrControl+Shift+K")?.displayString, "⇧ ⌘ + K")
        XCTAssertNil(HotkeyConflicts.parseAccelerator("Space"))
        XCTAssertNil(HotkeyConflicts.parseAccelerator("Alt+F13"))
    }

    func testMatchingIgnoresNonModifierBitsAndDedupes() {
        let withCapsLock = HotkeySpec(keyCode: 49, carbonModifiers: HotkeySpec.carbonOption | HotkeySpec.carbonShift | (1 << 10))
        XCTAssertTrue(HotkeyConflicts.matches(withCapsLock, .default))
        XCTAssertFalse(HotkeyConflicts.matches(.legacyDefault, .default))
        let dup = HotkeyConflict(appName: "Claude", action: "quick entry", spec: .default)
        XCTAssertEqual(HotkeyConflicts.find(.default, in: [dup, dup]).count, 1)
    }
}
