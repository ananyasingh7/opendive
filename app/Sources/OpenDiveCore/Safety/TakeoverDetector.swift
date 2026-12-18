// ABOUTME: Pure decision logic behind the global CGEventTap (SPEC §5.1, §8.1).
// ABOUTME: Filters magic-tagged synthetic events, detects >12pt physical moves / physical clicks, and Esc+Esc within 400 ms.

import CoreGraphics
import Foundation

public enum SyntheticEventTag {
    /// `"OPENDIVE"` as a big-endian Int64; written to `CGEventField.eventSourceUserData`.
    public static let magic: Int64 = 0x4F50_454E_4449_5645

    public static func isSynthetic(userData: Int64) -> Bool {
        userData == magic
    }
}

/// Minimal, framework-free description of an event seen by the tap.
public struct ObservedInputEvent: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case mouseMoved
        case mouseDragged
        case mouseDown
        case scrollWheel
        case keyDown(keyCode: UInt16, isAutorepeat: Bool)
        case other
    }

    public var kind: Kind
    /// Quartz global location.
    public var location: CGPoint
    public var userData: Int64
    /// Monotonic seconds.
    public var timestamp: TimeInterval
    /// Pointer is over one of OpenDive's own interactive windows (pill, drawer, takeover chip).
    public var insideOwnUI: Bool

    public init(kind: Kind, location: CGPoint, userData: Int64, timestamp: TimeInterval, insideOwnUI: Bool = false) {
        self.kind = kind
        self.location = location
        self.userData = userData
        self.timestamp = timestamp
        self.insideOwnUI = insideOwnUI
    }
}

public enum TakeoverDecision: Equatable, Sendable {
    case none
    case takeover(OverrideKind)
    case emergencyKill
}

/// Not thread-safe by itself; the event tap owns one instance on its dedicated thread.
public final class TakeoverDetector {
    public static let escapeKeyCode: UInt16 = 53
    public static let defaultJitterThreshold: CGFloat = 12
    public static let defaultDoubleEscWindow: TimeInterval = 0.400

    public let jitterThreshold: CGFloat
    public let doubleEscWindow: TimeInterval

    /// Whether mouse takeover is currently armed (session in ACTING, see `SessionState.armsMouseTakeover`).
    public var mouseTakeoverArmed: Bool = false {
        didSet { if !mouseTakeoverArmed { anchor = nil } }
    }

    /// Physical typing (any non-Esc, non-repeat key) takes over too. Armed only during autonomous Hermes / MCP runs,
    /// where nobody at the Mac asked for the run, so a keystroke means the person wants their machine back.
    /// Reported as `mouse_click` (the v1.4 `user.override` kind enum has no keyboard value; see handoff proposal).
    public var keyboardTakeoverArmed: Bool = false
    /// Whether Esc+Esc kill is armed (any non-IDLE session).
    public var killArmed: Bool = false {
        didSet { if !killArmed { lastEscTimestamp = nil } }
    }

    /// Reference point for jitter measurement: last synthetic cursor position, else first physical sample.
    private var anchor: CGPoint?
    private var lastEscTimestamp: TimeInterval?

    public init(jitterThreshold: CGFloat = TakeoverDetector.defaultJitterThreshold,
                doubleEscWindow: TimeInterval = TakeoverDetector.defaultDoubleEscWindow) {
        self.jitterThreshold = jitterThreshold
        self.doubleEscWindow = doubleEscWindow
    }

    /// The jitter reference the next physical move is measured from (diagnostics).
    public var referencePoint: CGPoint? { anchor }

    /// Records where OpenDive last placed the cursor, so the next physical sample is measured from there.
    public func noteSyntheticCursor(at point: CGPoint) {
        anchor = point
    }

    public func process(_ event: ObservedInputEvent) -> TakeoverDecision {
        if SyntheticEventTag.isSynthetic(userData: event.userData) {
            // Our own events re-anchor the jitter reference and never count as human input.
            switch event.kind {
            case .mouseMoved, .mouseDragged, .mouseDown: anchor = event.location
            default: break
            }
            return .none
        }

        // Hovering/clicking OpenDive's own pill, drawer or chip is talking to OpenDive, not taking over the desktop.
        // Re-anchor so leaving our UI is measured from where the pointer exited.
        if event.insideOwnUI {
            switch event.kind {
            case .mouseMoved, .mouseDragged, .mouseDown:
                anchor = event.location
                return .none
            default: break
            }
        }

        switch event.kind {
        case .keyDown(let keyCode, let isAutorepeat):
            if keyboardTakeoverArmed, keyCode != Self.escapeKeyCode, !isAutorepeat, !event.insideOwnUI {
                return .takeover(.mouseClick)
            }
            return processKey(keyCode: keyCode, isAutorepeat: isAutorepeat, timestamp: event.timestamp)

        case .mouseDown:
            guard mouseTakeoverArmed else { return .none }
            anchor = event.location
            return .takeover(.mouseClick)

        case .mouseMoved, .mouseDragged:
            guard mouseTakeoverArmed else { return .none }
            guard let reference = anchor else {
                anchor = event.location
                return .none
            }
            let distance = hypot(event.location.x - reference.x, event.location.y - reference.y)
            if distance > jitterThreshold {
                anchor = event.location
                return .takeover(.mouseMove)
            }
            return .none

        case .scrollWheel, .other:
            return .none
        }
    }

    private func processKey(keyCode: UInt16, isAutorepeat: Bool, timestamp: TimeInterval) -> TakeoverDecision {
        guard killArmed, keyCode == Self.escapeKeyCode, !isAutorepeat else { return .none }
        if let last = lastEscTimestamp, timestamp - last <= doubleEscWindow, timestamp >= last {
            lastEscTimestamp = nil
            return .emergencyKill
        }
        lastEscTimestamp = timestamp
        return .none
    }
}
