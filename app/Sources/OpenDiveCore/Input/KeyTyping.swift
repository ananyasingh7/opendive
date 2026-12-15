// ABOUTME: Plans type_text as one real keystroke per character: US-ANSI virtual key code + Shift for printable ASCII,
// ABOUTME: unicode-only events for everything else. Framework-free so the mapping is unit-tested.

import Foundation

/// One synthetic keystroke. `keyCode` nil means a unicode-only event (non-ASCII, emoji); `text` is always attached so
/// the right character arrives whatever the user's keyboard layout.
public struct KeyStroke: Equatable, Sendable {
    public var keyCode: UInt16?
    public var shift: Bool
    public var text: String

    public init(keyCode: UInt16?, shift: Bool, text: String) {
        self.keyCode = keyCode
        self.shift = shift
        self.text = text
    }
}

public enum KeyTyping {
    /// Shifted US-ANSI characters → the unshifted key that produces them.
    static let shiftedBase: [Character: String] = [
        "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
        "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
    ]
    /// Kept for unicode-only events: kVK_ANSI_A (0) is what every app already tolerates as a "text" key.
    public static let unicodeOnlyKeyCode: UInt16 = 0
    static let returnKey: UInt16 = 36
    static let tabKey: UInt16 = 48
    static let spaceKey: UInt16 = 49

    /// Newlines are Shift+Return (a line break in chat/compose fields, never "send"); `submit` sends a plain Return.
    public static func stroke(for character: Character) -> KeyStroke {
        switch character {
        case "\n", "\r\n", "\r": return KeyStroke(keyCode: returnKey, shift: true, text: "\r")
        case "\t": return KeyStroke(keyCode: tabKey, shift: false, text: "\t")
        case " ": return KeyStroke(keyCode: spaceKey, shift: false, text: " ")
        default: break
        }
        let text = String(character)
        guard character.isASCII else { return KeyStroke(keyCode: nil, shift: false, text: text) }
        if character.isLetter {
            let lower = text.lowercased()
            return KeyStroke(keyCode: KeyMap.keyCodes[lower], shift: character.isUppercase, text: text)
        }
        if let base = shiftedBase[character], let code = KeyMap.keyCodes[base] {
            return KeyStroke(keyCode: code, shift: true, text: text)
        }
        // Unshifted digits and punctuation; any other ASCII (control characters) goes unicode-only.
        return KeyStroke(keyCode: KeyMap.keyCodes[text], shift: false, text: text)
    }

    public static func strokes(for text: String) -> [KeyStroke] {
        text.map(stroke(for:))
    }
}
