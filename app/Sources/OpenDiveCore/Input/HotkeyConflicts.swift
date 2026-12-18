// ABOUTME: Parses other apps' stored global shortcuts (KeyboardShortcuts JSON, macOS symbolic hotkeys, Raycast, Alfred,
// ABOUTME: Electron accelerators) into HotkeySpecs and finds clashes with OpenDive's hotkey. Pure: the app does the reading.

import Foundation

/// Another app (or macOS) bound to the same key combination as OpenDive's global hotkey.
public struct HotkeyConflict: Equatable, Sendable {
    public var appName: String
    /// What the other shortcut does there ("launcher", "Select next input source", …).
    public var action: String
    public var spec: HotkeySpec

    public init(appName: String, action: String, spec: HotkeySpec) {
        self.appName = appName
        self.action = action
        self.spec = spec
    }

    /// "⌥ + Space also opens ChatGPT — both will respond".
    public var warning: String {
        "\(spec.displayString) also opens \(appName) (\(action)) — both will respond"
    }
}

public enum HotkeyConflicts {
    static let modifierMask = HotkeySpec.carbonCmd | HotkeySpec.carbonShift | HotkeySpec.carbonOption | HotkeySpec.carbonControl

    /// Same key and the same ⌘⌥⌃⇧ set (other Carbon bits such as caps lock are ignored).
    public static func matches(_ a: HotkeySpec, _ b: HotkeySpec) -> Bool {
        a.keyCode == b.keyCode && a.carbonModifiers & modifierMask == b.carbonModifiers & modifierMask
    }

    public static func find(_ spec: HotkeySpec, in candidates: [HotkeyConflict]) -> [HotkeyConflict] {
        var seen = Set<String>()
        return candidates.filter { matches(spec, $0.spec) && seen.insert("\($0.appName)|\($0.action)").inserted }
    }

    // MARK: Formats

    /// sindresorhus/KeyboardShortcuts (ChatGPT and many menu bar apps): `{"carbonKeyCode":49,"carbonModifiers":2048}`.
    public static func parseKeyboardShortcutsJSON(_ json: String) -> HotkeySpec? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let key = (object["carbonKeyCode"] as? NSNumber)?.uint32Value,
              let mods = (object["carbonModifiers"] as? NSNumber)?.uint32Value else { return nil }
        return HotkeySpec(keyCode: key, carbonModifiers: mods)
    }

    /// Cocoa `NSEvent.ModifierFlags` raw value → Carbon modifier mask.
    public static func carbon(fromCocoaFlags flags: UInt) -> UInt32 {
        var carbon: UInt32 = 0
        if flags & (1 << 17) != 0 { carbon |= HotkeySpec.carbonShift }
        if flags & (1 << 18) != 0 { carbon |= HotkeySpec.carbonControl }
        if flags & (1 << 19) != 0 { carbon |= HotkeySpec.carbonOption }
        if flags & (1 << 20) != 0 { carbon |= HotkeySpec.carbonCmd }
        return carbon
    }

    /// Names of the macOS symbolic hotkeys that can collide with a modifier + key global shortcut.
    static let symbolicNames: [Int: String] = [
        60: "Select the previous input source", 61: "Select next source in Input menu",
        64: "Show Spotlight search", 65: "Show Finder search window",
        32: "Mission Control", 33: "Application windows", 36: "Show Desktop",
        79: "Move left a space", 81: "Move right a space",
        162: "Show Launchpad", 163: "Show Notification Center", 175: "Turn Do Not Disturb on/off",
        184: "Screenshot and recording options", 28: "Save picture of screen as a file",
        29: "Copy picture of screen to the clipboard", 30: "Save picture of selected area as a file",
        31: "Copy picture of selected area to the clipboard", 98: "Show Help menu", 7: "Move focus to the menu bar",
        8: "Move focus to the Dock", 9: "Move focus to the active or next window", 27: "Move focus to the next window",
    ]

    /// `com.apple.symbolichotkeys` → `AppleSymbolicHotKeys`: id → {enabled, value: {parameters: [ascii, keyCode, flags]}}.
    /// Only enabled entries are returned.
    public static func parseSymbolicHotkeys(_ dict: [String: Any]) -> [HotkeyConflict] {
        dict.compactMap { id, raw in
            guard let entry = raw as? [String: Any], (entry["enabled"] as? NSNumber)?.boolValue == true,
                  let value = entry["value"] as? [String: Any], let params = value["parameters"] as? [NSNumber],
                  params.count == 3, params[1].intValue >= 0, params[1].intValue < 0xFFFF else { return nil }
            let spec = HotkeySpec(keyCode: params[1].uint32Value, carbonModifiers: carbon(fromCocoaFlags: params[2].uintValue))
            let name = Int(id).flatMap { symbolicNames[$0] } ?? "system shortcut #\(id)"
            return HotkeyConflict(appName: "macOS", action: name, spec: spec)
        }
        .sorted { $0.action < $1.action }
    }

    /// Raycast `raycastGlobalHotkey`, e.g. "Option-49", "Command-Shift-49".
    public static func parseRaycast(_ text: String) -> HotkeySpec? {
        let parts = text.split(separator: "-").map(String.init)
        guard let last = parts.last, let key = UInt32(last), parts.count >= 2 else { return nil }
        var mods: UInt32 = 0
        for part in parts.dropLast() {
            switch part.lowercased() {
            case "command", "cmd": mods |= HotkeySpec.carbonCmd
            case "option", "alt", "opt": mods |= HotkeySpec.carbonOption
            case "control", "ctrl": mods |= HotkeySpec.carbonControl
            case "shift": mods |= HotkeySpec.carbonShift
            default: return nil
            }
        }
        return HotkeySpec(keyCode: key, carbonModifiers: mods)
    }

    /// Alfred `hotkey/prefs.plist`: `key` (virtual key code) + `mod` (Cocoa modifier flags).
    public static func parseAlfred(key: Int, mod: Int) -> HotkeySpec? {
        guard key >= 0, key < 0xFFFF, mod > 0 else { return nil }
        return HotkeySpec(keyCode: UInt32(key), carbonModifiers: carbon(fromCocoaFlags: UInt(mod)))
    }

    /// Electron accelerator ("Alt+Space", "CommandOrControl+Shift+Space"), as Electron apps such as Claude store them.
    /// Only keys OpenDive can bind are understood (Space, Return, Tab, Esc, letters, digits).
    public static func parseAccelerator(_ text: String) -> HotkeySpec? {
        let parts = text.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count >= 2, let keyName = parts.last else { return nil }
        var mods: UInt32 = 0
        for part in parts.dropLast() {
            switch part.lowercased() {
            case "command", "cmd", "commandorcontrol", "cmdorctrl", "super", "meta": mods |= HotkeySpec.carbonCmd
            case "alt", "option": mods |= HotkeySpec.carbonOption
            case "control", "ctrl": mods |= HotkeySpec.carbonControl
            case "shift": mods |= HotkeySpec.carbonShift
            default: return nil
            }
        }
        let special: [String: UInt32] = ["space": 49, "return": 36, "enter": 36, "tab": 48, "esc": 53, "escape": 53]
        let lower = keyName.lowercased()
        if let code = special[lower] { return HotkeySpec(keyCode: code, carbonModifiers: mods) }
        if lower.count == 1, let code = KeyMap.keyCodes[lower] { return HotkeySpec(keyCode: UInt32(code), carbonModifiers: mods) }
        return nil
    }
}
