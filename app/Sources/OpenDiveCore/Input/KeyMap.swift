// ABOUTME: Maps tool key names (`["cmd","k"]`, "return", "f5", arrows) to macOS virtual key codes and modifier flags.
// ABOUTME: Framework-free so it can be unit-tested; CGEventFlags raw values are mirrored as constants.

import Foundation

public struct KeyModifiers: OptionSet, Sendable, Hashable {
    public let rawValue: UInt64
    public init(rawValue: UInt64) { self.rawValue = rawValue }

    // Mirrors CGEventFlags raw values.
    public static let shift = KeyModifiers(rawValue: 0x0002_0000)
    public static let control = KeyModifiers(rawValue: 0x0004_0000)
    public static let option = KeyModifiers(rawValue: 0x0008_0000)
    public static let command = KeyModifiers(rawValue: 0x0010_0000)
    public static let function = KeyModifiers(rawValue: 0x0080_0000)
}

public struct KeyChord: Equatable, Sendable {
    public var keyCode: UInt16?
    public var modifiers: KeyModifiers

    public init(keyCode: UInt16?, modifiers: KeyModifiers) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }
}

public enum KeyMapError: Error, Equatable, CustomStringConvertible {
    case unknownKey(String)
    case empty
    /// e.g. `right+right+down` (live test 20:03:46): a chord has at most one non-modifier key.
    case multipleKeys([String])

    public var description: String {
        switch self {
        case .unknownKey(let key): return "unknown key \"\(key)\""
        case .empty: return "no keys given"
        case .multipleKeys(let keys):
            return "Multiple non-modifier keys in one key_press (\(keys.joined(separator: "+"))); "
                + "send one key chord per action or use repeat"
        }
    }
}

public enum KeyMap {
    public static func modifier(named name: String) -> KeyModifiers? {
        switch name.lowercased() {
        case "cmd", "command", "meta", "super", "⌘": return .command
        case "shift", "⇧": return .shift
        case "opt", "option", "alt", "⌥": return .option
        case "ctrl", "control", "⌃": return .control
        case "fn", "function": return .function
        default: return nil
        }
    }

    /// ANSI US layout virtual key codes (Carbon `kVK_*`).
    public static let keyCodes: [String: UInt16] = {
        var map: [String: UInt16] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
            "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
            "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
            "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45,
            "m": 46, ".": 47, "`": 50,
            "plus": 24, "+": 24, "return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51,
            "escape": 53, "esc": 53, "forwarddelete": 117, "forward_delete": 117,
            "home": 115, "end": 119, "pageup": 116, "page_up": 116, "pagedown": 121, "page_down": 121,
            "left": 123, "arrowleft": 123, "right": 124, "arrowright": 124,
            "down": 125, "arrowdown": 125, "up": 126, "arrowup": 126,
            "capslock": 57, "help": 114,
        ]
        let functionKeys: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        for (i, code) in functionKeys.enumerated() { map["f\(i + 1)"] = code }
        return map
    }()

    /// Models often send `["cmd+space"]` or `["Cmd + Shift + T"]` instead of one key per element; split those.
    /// A lone "+" (or a trailing "+" as in "cmd++") stays the plus/equals key.
    static func expandCombos(_ keys: [String]) -> [String] {
        keys.flatMap { raw -> [String] in
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard trimmed.count > 1, trimmed.contains("+") else { return [trimmed] }
            var parts = trimmed.split(separator: "+", omittingEmptySubsequences: true)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if trimmed.hasSuffix("++") { parts.append("=") } // ⇧= is "+" on ANSI; "+" alone maps to the = key
            return parts
        }
    }

    /// Parses a combo such as `["cmd", "shift", "t"]`. A combo may be modifiers-only (keyCode nil).
    public static func chord(_ keys: [String]) throws -> KeyChord {
        guard !keys.isEmpty else { throw KeyMapError.empty }
        var modifiers: KeyModifiers = []
        var keyCode: UInt16?
        var keyNames: [String] = []
        for raw in expandCombos(keys) {
            let name = raw.trimmingCharacters(in: .whitespaces)
            if let mod = modifier(named: name) {
                modifiers.insert(mod)
                continue
            }
            guard let code = keyCodes[name.lowercased()] ?? keyCodes[name] else {
                throw KeyMapError.unknownKey(raw)
            }
            keyCode = code
            keyNames.append(name)
        }
        guard keyNames.count <= 1 else { throw KeyMapError.multipleKeys(keyNames) }
        return KeyChord(keyCode: keyCode, modifiers: modifiers)
    }
}
