// ABOUTME: v1.3 `mouse_path`: validates the point list / duration / modifiers and plans a constant-speed sample sequence
// ABOUTME: that passes through every vertex exactly. Pure; the executor posts the events and handles abort cleanup.

import CoreGraphics
import Foundation

public enum MousePathPlan {
    /// The daemon allows 2…512 points (tools.py MousePath); the app accepts the same so valid calls never bounce.
    public static let pointRange = 2...512
    public static let defaultDurationMs = 350
    public static let durationRangeMs = 40...4000
    /// Event spacing while dragging (~120 Hz).
    public static let sampleInterval: TimeInterval = 0.008
    public static let allowedModifiers: Set<String> = ["cmd", "shift", "opt", "ctrl"]

    public enum ValidationError: Error, Equatable, CustomStringConvertible {
        case pointCount(Int)
        case malformedPoint(Int)
        case outOfRange(Int)
        case modifier(String)

        public var description: String {
            switch self {
            case .pointCount(let n): return "mouse_path needs 2…512 points, got \(n)"
            case .malformedPoint(let i): return "mouse_path point \(i) must be [x, y]"
            case .outOfRange(let i): return "mouse_path point \(i) is outside 0..1000"
            case .modifier(let m): return "mouse_path modifier \(m) is not one of cmd, shift, opt, ctrl"
            }
        }
    }

    /// Normalized points (0..1000) after validation.
    public static func validate(points: [[Double]]?, modifiers: [String]?) throws -> [CGPoint] {
        let raw = points ?? []
        guard pointRange.contains(raw.count) else { throw ValidationError.pointCount(raw.count) }
        let parsed = try raw.enumerated().map { index, p -> CGPoint in
            guard p.count == 2, p[0].isFinite, p[1].isFinite else { throw ValidationError.malformedPoint(index) }
            guard (0...1000).contains(p[0]), (0...1000).contains(p[1]) else { throw ValidationError.outOfRange(index) }
            return CGPoint(x: p[0], y: p[1])
        }
        if let bad = (modifiers ?? []).first(where: { !allowedModifiers.contains($0.lowercased()) }) {
            throw ValidationError.modifier(bad)
        }
        return parsed
    }

    public static func duration(ms: Int?) -> TimeInterval {
        TimeInterval(min(max(ms ?? defaultDurationMs, durationRangeMs.lowerBound), durationRangeMs.upperBound)) / 1000
    }

    /// Samples after the start point, at constant speed along the polyline, hitting every vertex. Each segment gets
    /// at least one sample; consecutive duplicate points are skipped.
    public static func samples(_ points: [CGPoint], duration: TimeInterval, interval: TimeInterval = sampleInterval) -> [CGPoint] {
        guard points.count >= 2 else { return [] }
        let segments = zip(points, points.dropFirst()).map { ($0, $1, hypot($1.x - $0.x, $1.y - $0.y)) }.filter { $0.2 > 0 }
        let total = segments.reduce(0) { $0 + $1.2 }
        guard total > 0 else { return [points.last!] }
        let budget = max(segments.count, Int((duration / interval).rounded()))
        var out: [CGPoint] = []
        for (from, to, length) in segments {
            let steps = max(1, Int((Double(budget) * Double(length / total)).rounded()))
            for k in 1...steps {
                let t = CGFloat(k) / CGFloat(steps)
                out.append(CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t))
            }
        }
        return out
    }
}

/// Pauses that make AppKit treat a synthetic press-move-release as a real handle drag (resize / endpoint / move),
/// not a click or a dropped gesture. Applies to `mouse_drag` and `mouse_path` only; `mouse_click` is untouched.
public struct DragTiming: Equatable, Sendable {
    /// Hover at the start point after a `mouseMoved`, so the app hit-tests the handle and shows its cursor.
    public var hover: TimeInterval
    /// Button held still before the first `leftMouseDragged`, so the press is a drag start, not a click.
    public var hold: TimeInterval
    /// Still at the destination before `leftMouseUp`, so the app commits the transform.
    public var settle: TimeInterval

    public init(hover: TimeInterval, hold: TimeInterval, settle: TimeInterval) {
        self.hover = hover
        self.hold = hold
        self.settle = settle
    }

    /// +145 ms per drag in total; drags are rare, and correctness beats those milliseconds.
    public static let handle = DragTiming(hover: 0.04, hold: 0.07, settle: 0.035)
    public static let none = DragTiming(hover: 0, hold: 0, settle: 0)
}

/// Drives one drag (`mouse_drag` or `mouse_path`): hold modifiers → move to start + hover → button down + hold →
/// `leftMouseDragged` through the samples (each carrying its delta) → settle → button up → release modifiers.
/// Whatever fails or aborts mid-way, every pressed modifier and the button are released (in reverse order), so a
/// key or button can never stay stuck. Event posting and sleeping are injected so the sequence is unit-tested.
public enum MousePathDriver {
    public enum Event: Equatable, Sendable {
        case keyDown(UInt16, KeyModifiers)
        case keyUp(UInt16, KeyModifiers)
        case moved(CGPoint, KeyModifiers)
        case mouseDown(CGPoint, KeyModifiers)
        /// `delta` → `kCGMouseEventDeltaX/Y` (integer points since the previous event; AppKit's `NSEvent.deltaX/Y`).
        case dragged(CGPoint, delta: CGVector, KeyModifiers)
        case mouseUp(CGPoint, KeyModifiers)
    }

    /// Modifier key codes (kVK_*), in the order they are pressed.
    public static func modifierKeys(_ names: [String]) -> [(flag: KeyModifiers, keyCode: UInt16)] {
        let order: [(String, KeyModifiers, UInt16)] = [("ctrl", .control, 59), ("opt", .option, 58), ("shift", .shift, 56),
                                                       ("cmd", .command, 55)]
        let wanted = Set(names.compactMap(KeyMap.modifier(named:)).map(\.rawValue))
        return order.filter { wanted.contains($0.1.rawValue) }.map { ($0.1, $0.2) }
    }

    /// - Parameters:
    ///   - start: where the button goes down (global). `samples`: the drag path after it (last = release point).
    ///   - interval: sleep after each dragged event. `timing`: hover / hold / settle pauses.
    ///   - checkAbort: throws to stop (takeover / cancel), checked before every step; `post` throws on event failure.
    public static func run(start: CGPoint, samples: [CGPoint], modifiers: [String], interval: TimeInterval,
                           timing: DragTiming = .handle,
                           post: (Event) throws -> Void, checkAbort: () throws -> Void,
                           sleep: (TimeInterval) -> Void, cursor: () -> CGPoint) throws {
        let keys = modifierKeys(modifiers)
        var held: KeyModifiers = []
        var pressed: [(flag: KeyModifiers, keyCode: UInt16)] = []
        var buttonDown = false
        defer {
            if buttonDown { try? post(.mouseUp(cursor(), held)) }
            for key in pressed.reversed() {
                held.remove(key.flag)
                try? post(.keyUp(key.keyCode, held))
            }
        }
        for key in keys {
            // The flag joins `held` only once its key is really down, so a failed press never leaks into releases.
            try post(.keyDown(key.keyCode, held.union(key.flag)))
            held.insert(key.flag)
            pressed.append(key)
        }
        try checkAbort()
        try post(.moved(start, held))
        if timing.hover > 0 { sleep(timing.hover) }
        try checkAbort()
        try post(.mouseDown(start, held))
        buttonDown = true
        if timing.hold > 0 { sleep(timing.hold) }
        var previous = start
        for point in samples {
            try checkAbort()
            // Integer deltas, carried so rounding never drifts from the absolute position.
            let delta = CGVector(dx: (point.x - previous.x).rounded(), dy: (point.y - previous.y).rounded())
            try post(.dragged(point, delta: delta, held))
            previous = CGPoint(x: previous.x + delta.dx, y: previous.y + delta.dy)
            sleep(interval)
        }
        if timing.settle > 0 { sleep(timing.settle) }
        try checkAbort()
        try post(.mouseUp(samples.last ?? start, held))
        buttonDown = false
    }
}
