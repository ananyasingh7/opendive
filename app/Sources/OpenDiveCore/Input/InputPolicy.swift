// ABOUTME: Pure execution policy for desktop actions: Guide-mode hard lock, batch limits, target resolution, pacing.
// ABOUTME: The CGEvent executor consults this before emitting any event (SPEC §8.1.3 defense-in-depth).

import CoreGraphics
import Foundation

public enum InputPolicy {
    /// Every desktop action tool is a mutation and is refused in Guide mode (SPEC §5.2A "Blocked in Guide Mode").
    public static func isAllowed(_ tool: ActionTool, mode: SessionMode) -> Bool {
        mode == .act
    }

    public enum BatchValidation: Equatable {
        case ok
        case empty
        case tooMany(Int)
    }

    public static func validate(_ payload: ActionExecutePayload) -> BatchValidation {
        if payload.actions.isEmpty { return .empty }
        if payload.actions.count > ActionExecutePayload.maxActions { return .tooMany(payload.actions.count) }
        return .ok
    }

    /// Clamp for the `wait` tool (100..5000 ms).
    public static func clampedWaitMs(_ ms: Int?) -> Int {
        min(max(ms ?? 500, 100), 5000)
    }

    /// Type via clipboard paste above this many characters (SPEC §5.2A type_text).
    public static let pasteThreshold = 80
    /// Fastest: plain printable ASCII at least this long is pasted. Measured crossover (Phase 3 bench): paste costs a
    /// fixed ~130 ms (⌘V + 120 ms for the app to read the clipboard) vs ~4 ms/char typing, so shorter text types faster.
    public static let fastestPasteThreshold = 40

    /// System authentication / login UI that synthetic input must never reach (a password dialog appeared mid
    /// self-test in Phase 3 and took the keystrokes meant for the scratch field).
    public static let protectedFrontmostBundles: Set<String> = [
        "com.apple.securityagent", "com.apple.loginwindow", "com.apple.coreautha", "com.apple.localauthentication.uiagent",
        "com.apple.screensaver.engine",
    ]

    public static func isProtectedFrontmost(bundleId: String?) -> Bool {
        guard let id = bundleId?.lowercased() else { return false }
        return protectedFrontmostBundles.contains(id)
    }

    /// Paste instead of per-key typing? Non-ASCII, control characters and newlines always type in Fastest below 80.
    public static func shouldPaste(_ text: String, speed: SpeedMode) -> Bool {
        if text.count > pasteThreshold { return true }
        guard speed == .fastest, text.count >= fastestPasteThreshold else { return false }
        return text.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value < 0x7F }
    }
}

/// Speed-dependent pacing (SPEC §3.2).
public struct ExecutionPacing: Equatable, Sendable {
    /// Pointer glide duration; 0 = warp with a single mouseMoved (Fastest).
    public var cursorAnimation: TimeInterval
    public var settle: TimeInterval
    public var interActionDelay: TimeInterval
    /// Gap after each keystroke. Live test: 27 chars in 10 ms (16-char unicode chunks) were dropped by Calendar and
    /// Messages; one real keystroke per character with these gaps is what AppKit/Catalyst text fields keep up with.
    public var keystrokeDelay: TimeInterval
    /// Time between a keystroke's key-down and key-up.
    public var keyHold: TimeInterval
    /// Pause before the `submit` Return so the app has processed the last character.
    public var preSubmitDelay: TimeInterval
    /// Pause after arriving at the target before mouse-down (hover state).
    public var clickHover: TimeInterval = 0.015
    /// Mouse button hold between down and up.
    public var clickHold: TimeInterval = 0.018
    /// Gap between the clicks of a double/triple click (well inside the system double-click interval).
    public var multiClickGap: TimeInterval = 0.060
    /// key_press chord hold.
    public var chordHold: TimeInterval = 0.008
    /// Gap between `repeat`ed key_press chords (never after the last one).
    public var keyRepeatGap: TimeInterval = 0.020
    /// The speed these values were made for (paste policy).
    public var speed: SpeedMode = .normal

    /// Fastest drops the glide (warp + one mouseMoved) and keeps only the holds native controls need (Phase 2); Normal
    /// is still a visible glide but tightened twice (Phase 1: 180/30/25 ms → Phase 2: 120/15/18 → Phase 3: 55/8/12).
    public static func forSpeed(_ speed: SpeedMode) -> ExecutionPacing {
        switch speed {
        case .normal:
            // Phase 3: 55 ms glide, 8 ms hover, 12 ms hold (click ≈ 75–85 ms); ~7 ms/char typing.
            return ExecutionPacing(cursorAnimation: 0.055, settle: 0.150, interActionDelay: 0.020,
                                   keystrokeDelay: 0.0035, keyHold: 0.0025, preSubmitDelay: 0.030,
                                   clickHover: 0.008, clickHold: 0.012, multiClickGap: 0.060, chordHold: 0.008, keyRepeatGap: 0.015,
                                   speed: .normal)
        case .fastest:
            // Phase 3: ~3–4 ms/char typing.
            return ExecutionPacing(cursorAnimation: 0, settle: 0.050, interActionDelay: 0.010,
                                   keystrokeDelay: 0.0015, keyHold: 0.0012, preSubmitDelay: 0.020,
                                   clickHover: 0.002, clickHold: 0.006, multiClickGap: 0.035, chordHold: 0.005, keyRepeatGap: 0.008,
                                   speed: .fastest)
        }
    }
}

public enum TargetResolutionError: Error, Equatable {
    case missingTarget
    case unknownElement(String)
}

public enum TargetResolver {
    /// Resolves `element_id` (preferred, via live AX lookup returning a global rect) or normalized `x`,`y`.
    public static func resolve(
        x: Double?, y: Double?, elementId: String?,
        mapper: CoordinateMapper,
        elementLookup: (String) -> CGRect?
    ) throws -> CGPoint {
        if let elementId, !elementId.isEmpty {
            if let rect = elementLookup(elementId) {
                return CGPoint(x: rect.midX, y: rect.midY)
            }
            // Fall back to coordinates if supplied alongside a stale id.
            guard x != nil, y != nil else { throw TargetResolutionError.unknownElement(elementId) }
        }
        guard let x, let y else { throw TargetResolutionError.missingTarget }
        return mapper.globalPoint(nx: x, ny: y)
    }

    /// Eased cubic interpolation (matches the mockup's cubic-bezier(0.2, 0.8, 0.2, 1) feel closely enough).
    public static func easedPath(from start: CGPoint, to end: CGPoint, steps: Int) -> [CGPoint] {
        guard steps > 1 else { return [end] }
        return (1...steps).map { i in
            let t = Double(i) / Double(steps)
            let eased = 1 - pow(1 - t, 3)
            return CGPoint(x: start.x + (end.x - start.x) * eased, y: start.y + (end.y - start.y) * eased)
        }
    }
}
