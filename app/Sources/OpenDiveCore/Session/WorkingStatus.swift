// ABOUTME: Human-readable "what OpenDive is doing right now" labels (Thinking… / Opening Calendar… / Typing…)
// ABOUTME: for the pill and caption chip, derived from the action being executed.

import Foundation

public enum WorkingStatus {
    public static let thinking = "Thinking…"
    public static let working = "Working…"
    public static let speaking = "Speaking…"

    public static func label(for action: ActionSpec) -> String {
        let a = action.args
        switch action.tool {
        case .focusApp:
            let name = a.appName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return name.isEmpty ? "Switching apps…" : "Opening \(name)…"
        case .mouseClick:
            if a.button?.lowercased() == "right" { return "Right-clicking…" }
            return (a.clicks ?? 1) >= 2 ? "Double-clicking…" : "Clicking…"
        case .mouseMove: return "Moving pointer…"
        case .mouseDrag: return "Dragging…"
        case .scroll: return "Scrolling…"
        case .typeText: return "Typing…"
        case .keyPress:
            guard let keys = a.keys, !keys.isEmpty else { return "Pressing keys…" }
            return "Pressing \(prettyKeys(keys.joined(separator: "+")))…"
        case .wait: return "Waiting for the screen…"
        case .menuSelect:
            guard let last = a.path?.last, !last.isEmpty else { return "Choosing a menu command…" }
            return "Choosing \(last)…"
        case .axAction: return a.action == "set_value" ? "Setting a value…" : "Pressing a control…"
        case .mousePath: return "Drawing…"
        }
    }

    /// "cmd+shift+t" → "⌘⇧T", "return" → "↩", "tab" → "⇥".
    public static func prettyKeys(_ keys: String) -> String {
        let symbols: [String: String] = [
            "cmd": "⌘", "command": "⌘", "shift": "⇧", "option": "⌥", "opt": "⌥", "alt": "⌥",
            "ctrl": "⌃", "control": "⌃", "fn": "fn ", "return": "↩", "enter": "↩", "tab": "⇥",
            "escape": "Esc", "esc": "Esc", "delete": "⌫", "backspace": "⌫", "space": "Space",
            "up": "↑", "down": "↓", "left": "←", "right": "→",
        ]
        let parts = keys.split(separator: "+", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        return parts.map { part in
            if part.isEmpty { return "+" }
            if let symbol = symbols[part.lowercased()] { return symbol }
            return part.count == 1 ? part.uppercased() : part.capitalized
        }.joined()
    }
}
