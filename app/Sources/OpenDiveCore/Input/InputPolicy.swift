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

    /// Phase 2 (perf bench): Fastest drops the glide (warp + one mouseMoved) and keeps only the holds that native
    /// controls need; Normal stays human-paced but without the 30 ms hover / 25 ms hold / 180 ms glide of Phase 1.
    public static func forSpeed(_ speed: SpeedMode) -> ExecutionPacing {
        switch speed {
        case .normal:
            return ExecutionPacing(cursorAnimation: 0.120, settle: 0.150, interActionDelay: 0.040,
                                   keystrokeDelay: 0.013, keyHold: 0.010, preSubmitDelay: 0.040,
                                   clickHover: 0.015, clickHold: 0.018, multiClickGap: 0.060, chordHold: 0.008, keyRepeatGap: 0.020)
        case .fastest:
            return ExecutionPacing(cursorAnimation: 0, settle: 0.050, interActionDelay: 0.010,
                                   keystrokeDelay: 0.007, keyHold: 0.005, preSubmitDelay: 0.040,
                                   clickHover: 0.002, clickHold: 0.006, multiClickGap: 0.035, chordHold: 0.005, keyRepeatGap: 0.008)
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
