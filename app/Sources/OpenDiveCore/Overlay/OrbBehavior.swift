// ABOUTME: Orb semantics independent of rendering: which visual mood a session state maps to, and what a click on the orb
// ABOUTME: means (interrupt speech vs. open controls). Kept pure so the UI rules are unit-tested.

import Foundation

/// Visual mood of the orb; each has its own dual-tone palette and motion profile.
public enum OrbMood: String, Sendable, CaseIterable, Equatable {
    case idle, listening, thinking, acting, speaking, paused, alert

    public static func resolve(state: SessionState, speaking: Bool, reflexActive: Bool) -> OrbMood {
        switch state {
        case .countdownBuffer, .awaitingConfirmation: return .alert
        case .idle: return .idle
        case .pausedUserTakeover: return speaking ? .speaking : .paused
        default: break
        }
        if speaking { return .speaking }
        if reflexActive { return .acting }
        switch state {
        case .listening: return .listening
        case .thinking: return .thinking
        case .acting, .guiding: return .acting
        default: return .idle
        }
    }

    /// Motion energy 0…1 (rotation speed, ripple frequency) before audio modulation.
    public var baseEnergy: Double {
        switch self {
        case .idle, .paused: return 0.15
        case .listening: return 0.35
        case .speaking: return 0.5
        case .thinking: return 0.75
        case .acting: return 0.9
        case .alert: return 0.6
        }
    }
}

public enum OrbClickIntent: Equatable, Sendable {
    /// Silence TTS right now (local flush + `audio.interrupt {user_click}`).
    case interruptSpeech
    /// Show / hide the compact control popover.
    case toggleControls
}

public enum OrbClickPolicy {
    /// A plain click: while OpenDive is talking it always means "stop talking"; otherwise it opens the controls.
    public static func intent(speaking: Bool) -> OrbClickIntent {
        speaking ? .interruptSpeech : .toggleControls
    }

    /// Pointer travel (points) below which a press is a click, above which it is a drag.
    public static let dragThreshold: Double = 3

    public static func isDrag(dx: Double, dy: Double) -> Bool {
        (dx * dx + dy * dy).squareRoot() >= dragThreshold
    }
}
