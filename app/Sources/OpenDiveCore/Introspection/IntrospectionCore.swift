// ABOUTME: Pure helpers behind on-demand introspection and native commands: menu shortcut rendering, menu filtering,
// ABOUTME: Vision → 0..1000 geometry, generation-scoped handle tables, AX value/action mapping. AX/Vision calls live in the app.

import CoreGraphics
import Foundation

// MARK: - Menu shortcuts

public enum MenuShortcut {
    // kAXMenuItemModifier* (HIServices/AXAttributeConstants.h).
    public static let shiftBit = 1 << 0
    public static let optionBit = 1 << 1
    public static let controlBit = 1 << 2
    public static let noCommandBit = 1 << 3

    /// "⌃⌥⇧⌘G" from `AXMenuItemCmdChar` / `CmdModifiers` / `CmdVirtualKey` / `CmdGlyph`; nil when the item has no shortcut.
    public static func format(cmdChar: String?, modifiers: Int?, virtualKey: Int?, glyph: Int?) -> String? {
        guard let key = keyName(cmdChar: cmdChar, virtualKey: virtualKey, glyph: glyph) else { return nil }
        let mods = modifiers ?? 0
        var out = ""
        if mods & controlBit != 0 { out += "⌃" }
        if mods & optionBit != 0 { out += "⌥" }
        if mods & shiftBit != 0 { out += "⇧" }
        if mods & noCommandBit == 0 { out += "⌘" }
        return out + key
    }

    static func keyName(cmdChar: String?, virtualKey: Int?, glyph: Int?) -> String? {
        if let glyph, glyph > 0, let name = glyphs[glyph] { return name }
        if let raw = cmdChar, let scalar = raw.unicodeScalars.first {
            if let name = functionKeys[scalar.value] { return name }
            if (0xF704...0xF70F).contains(scalar.value) { return "F\(scalar.value - 0xF704 + 1)" }
            if raw == " " { return "Space" }
            let printable = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.controlCharacters))
            if !printable.isEmpty { return printable.uppercased() }
        }
        if let virtualKey, let name = virtualKeys[virtualKey] { return name }
        return nil
    }

    // kMenu*Glyph (Carbon Menus.h).
    static let glyphs: [Int: String] = [
        2: "⇥", 4: "⌤", 9: "Space", 10: "⌦", 11: "↩", 23: "⌫", 27: "⎋",
        100: "←", 101: "→", 104: "↑", 106: "↓", 111: "F1", 112: "F2", 113: "F3", 114: "F4", 115: "F5", 116: "F6",
        117: "F7", 118: "F8", 119: "F9", 120: "F10", 121: "F11", 122: "F12",
    ]
    // NSEvent function-key unicode (NSUpArrowFunctionKey …).
    static let functionKeys: [UInt32: String] = [0xF700: "↑", 0xF701: "↓", 0xF702: "←", 0xF703: "→", 0xF728: "⌦",
                                                 0x7F: "⌫", 0x08: "⌫", 0x0D: "↩", 0x03: "⌤", 0x09: "⇥", 0x1B: "⎋"]
    // Virtual key codes with no printable character.
    static let virtualKeys: [Int: String] = [
        36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 53: "⎋", 117: "⌦", 123: "←", 124: "→", 125: "↓", 126: "↑",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10",
        103: "F11", 111: "F12",
    ]
}

// MARK: - Menu filtering

/// One actionable menu item found by the menu bar walk.
public struct MenuEntry: Equatable, Sendable {
    public var path: [String]
    public var enabled: Bool
    public var marked: Bool
    public var shortcut: String?

    public init(path: [String], enabled: Bool, marked: Bool, shortcut: String?) {
        self.path = path
        self.enabled = enabled
        self.marked = marked
        self.shortcut = shortcut
    }
}

public enum MenuMatch {
    /// Comparable menu title: trimmed, case-folded, "..." == "…".
    public static func normalize(_ title: String) -> String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "...", with: "…")
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// `path` starts with `prefix` (segment by segment, normalized).
    public static func hasPrefix(_ path: [String], _ prefix: [String]) -> Bool {
        guard prefix.count <= path.count else { return false }
        return zip(path, prefix).allSatisfy { normalize($0) == normalize($1) }
    }

    /// Could a menu at `path` still lead to items under `prefix`? (Prunes the walk.)
    public static func mayContain(_ path: [String], prefix: [String]) -> Bool {
        zip(path, prefix).allSatisfy { normalize($0) == normalize($1) }
    }

    /// Case-insensitive substring of any path segment (or of the joined path, for "insert shape").
    public static func matches(_ path: [String], query: String?) -> Bool {
        guard let q = query.map(normalize), !q.isEmpty else { return true }
        let segments = path.map(normalize)
        return segments.contains { $0.contains(q) } || segments.joined(separator: " ").contains(q)
    }

    /// Filters + caps; `truncated` when more items matched than were returned.
    public static func select(_ entries: [MenuEntry], prefix: [String]?, query: String?, maxItems: Int)
        -> (items: [MenuEntry], truncated: Bool) {
        let matching = entries.filter { hasPrefix($0.path, prefix ?? []) && matches($0.path, query: query) }
        return (Array(matching.prefix(maxItems)), matching.count > maxItems)
    }

    /// The entry whose path equals `path` (normalized), if any.
    public static func find(_ path: [String], in entries: [MenuEntry]) -> MenuEntry? {
        entries.first { $0.path.count == path.count && hasPrefix($0.path, path) }
    }
}

// MARK: - Vision geometry

public enum VisionGeometry {
    /// Vision's normalized bounding box (origin bottom-left, 0…1 of the analysed image, which is `roi` of the frame or
    /// the whole frame) → `[x1, y1, x2, y2]` in top-left 0..1000 viewport coordinates.
    public static func viewportBounds(_ box: CGRect, roi: NormalizedROI?) -> [Int] {
        let (ox, oy, w, h): (Double, Double, Double, Double) = roi.map {
            (Double($0.x1), Double($0.y1), Double($0.x2 - $0.x1), Double($0.y2 - $0.y1))
        } ?? (0, 0, 1000, 1000)
        func clamp(_ v: Double) -> Int { min(max(Int(v.rounded()), 0), 1000) }
        let x1 = clamp(ox + Double(box.minX) * w)
        let x2 = clamp(ox + Double(box.maxX) * w)
        let y1 = clamp(oy + (1 - Double(box.maxY)) * h)
        let y2 = clamp(oy + (1 - Double(box.minY)) * h)
        return [x1, y1, max(x2, x1 + 1), max(y2, y1 + 1)]
    }

    /// Pixel crop (top-left origin) of a 0..1000 `roi` in an image of `size`.
    public static func pixelRect(_ roi: NormalizedROI, imageSize: CGSize) -> CGRect {
        CGRect(x: (CGFloat(roi.x1) * imageSize.width / 1000).rounded(.down),
               y: (CGFloat(roi.y1) * imageSize.height / 1000).rounded(.down),
               width: (CGFloat(roi.x2 - roi.x1) * imageSize.width / 1000).rounded(.up),
               height: (CGFloat(roi.y2 - roi.y1) * imageSize.height / 1000).rounded(.up))
            .intersection(CGRect(origin: .zero, size: imageSize))
    }

    /// Small regions get Vision's accurate (slower) recognizer; whole frames the fast one.
    public static func prefersAccurate(_ roi: NormalizedROI?) -> Bool {
        guard let roi else { return false }
        return (roi.x2 - roi.x1) * (roi.y2 - roi.y1) <= 250_000 // ≤ 25% of the frame
    }

    /// Do two 0..1000 boxes overlap?
    public static func overlaps(_ a: [Int], _ b: [Int]) -> Bool {
        a.count == 4 && b.count == 4 && a[0] < b[2] && b[0] < a[2] && a[1] < b[3] && b[1] < a[3]
    }
}

// MARK: - Scoped handles

/// Live handles (AXUIElement in the app; anything in tests) behind scoped ids (`m1…`, `x1…`), valid for one app (pid)
/// and one generation. A new app/window or a new request of the same kind starts a new generation.
public struct ScopedHandleTable<Handle> {
    public private(set) var pid: Int32?
    public private(set) var generation = 0
    private var entries: [String: Handle] = [:]
    private var next = 0
    public let prefix: String

    public init(prefix: String) { self.prefix = prefix }

    public mutating func reset(pid: Int32?) {
        self.pid = pid
        generation += 1
        entries.removeAll()
        next = 0
    }

    public mutating func insert(_ handle: Handle) -> String {
        next += 1
        let id = "\(prefix)\(next)"
        entries[id] = handle
        return id
    }

    /// The handle for `id`, only while the table still belongs to `pid`.
    public func lookup(_ id: String, pid: Int32?) -> Handle? {
        guard let pid, pid == self.pid else { return nil }
        return entries[id]
    }

    public var count: Int { entries.count }
}

// MARK: - AX values and actions

public enum NativeAXAction: String, CaseIterable, Sendable {
    case press
    case showMenu = "show_menu"
    case confirm, increment, decrement
    case setValue = "set_value"

    /// The AX action name (`kAXPressAction` …); nil for `set_value`, which is an attribute write.
    public var axName: String? {
        switch self {
        case .press: return "AXPress"
        case .showMenu: return "AXShowMenu"
        case .confirm: return "AXConfirm"
        case .increment: return "AXIncrement"
        case .decrement: return "AXDecrement"
        case .setValue: return nil
        }
    }
}

public enum AXValueText {
    public static let maxLength = 160

    /// A safe, short string for an AX value: strings, numbers and booleans only (never secure fields — callers skip
    /// those before reading). Other types (AXValue structs, elements, arrays) are omitted.
    public static func describe(_ value: Any?) -> JSONValue? {
        switch value {
        case let s as String:
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return nil }
            return .string(t.count > maxLength ? String(t.prefix(maxLength)) + "…" : t)
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
            let d = n.doubleValue
            guard d.isFinite else { return nil }
            return .number((d * 1000).rounded() / 1000)
        default:
            return nil
        }
    }

    /// Roles whose contents must never be read or written.
    public static func isSecure(role: String?, subrole: String?) -> Bool {
        role == "AXSecureTextField" || subrole == "AXSecureTextField"
    }
}
