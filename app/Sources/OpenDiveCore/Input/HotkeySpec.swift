// ABOUTME: Persistable global hotkey description (default ⌥ ⇧ + Space) with a human-readable rendering.
// ABOUTME: Carbon modifier masks are mirrored here so the spec stays framework-free and testable.

import Foundation

public struct HotkeySpec: Codable, Equatable, Sendable {
    // Carbon modifier masks (HIToolbox/Events.h).
    public static let carbonCmd: UInt32 = 1 << 8
    public static let carbonShift: UInt32 = 1 << 9
    public static let carbonOption: UInt32 = 1 << 11
    public static let carbonControl: UInt32 = 1 << 12

    /// ⌥ ⇧ + Space. Was ⌥ + Space until 2026-12-15, which ChatGPT's launcher also uses (both apps opened at once);
    /// ⌥ ⇧ + Space is free of macOS symbolic hotkeys and of ChatGPT/Raycast/Alfred/Claude defaults.
    public static let `default` = HotkeySpec(keyCode: 49, carbonModifiers: carbonOption | carbonShift)
    /// The pre-2026-12-15 default; a saved ⌥ + Space that clashes with another app gets a one-click switch.
    public static let legacyDefault = HotkeySpec(keyCode: 49, carbonModifiers: carbonOption)

    public var keyCode: UInt32
    public var carbonModifiers: UInt32

    public init(keyCode: UInt32, carbonModifiers: UInt32) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
    }

    /// A hotkey must carry at least one of ⌘ ⌥ ⌃ so plain typing never triggers it.
    public var isValid: Bool {
        carbonModifiers & (Self.carbonCmd | Self.carbonOption | Self.carbonControl) != 0
    }

    /// e.g. "⌥ + Space", "⌃ ⇧ + K".
    public var displayString: String {
        var mods: [String] = []
        if carbonModifiers & Self.carbonControl != 0 { mods.append("⌃") }
        if carbonModifiers & Self.carbonOption != 0 { mods.append("⌥") }
        if carbonModifiers & Self.carbonShift != 0 { mods.append("⇧") }
        if carbonModifiers & Self.carbonCmd != 0 { mods.append("⌘") }
        let key = Self.keyName(for: UInt16(truncatingIfNeeded: keyCode))
        return mods.isEmpty ? key : mods.joined(separator: " ") + " + " + key
    }

    public static func keyName(for keyCode: UInt16) -> String {
        let special: [UInt16: String] = [
            49: "Space", 36: "Return", 48: "Tab", 51: "Delete", 53: "Esc",
            123: "←", 124: "→", 125: "↓", 126: "↑",
        ]
        if let s = special[keyCode] { return s }
        if let entry = KeyMap.keyCodes.first(where: { $0.value == keyCode && $0.key.count <= 3 }) {
            return entry.key.uppercased()
        }
        return "Key \(keyCode)"
    }
}
