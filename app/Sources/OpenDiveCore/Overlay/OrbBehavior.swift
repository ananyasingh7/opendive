// ABOUTME: Orb semantics independent of rendering: which visual mood a session state maps to, and what a click on the orb
// ABOUTME: means (interrupt speech vs. open controls). Kept pure so the UI rules are unit-tested.

import Foundation

/// Visual mood of the orb; each has its own dual-tone palette and motion profile.
public enum OrbMood: String, Sendable, CaseIterable, Equatable {
    case idle, listening, thinking, acting, speaking, paused, alert
    /// The turn ended with a question for the user: gentle amber pulse until they answer.
    case needsYou
    /// The turn stopped before finishing (step limit, interrupted): muted, cool settle.
    case stopped
    /// The turn failed (network / model error): red flash, then a calm red ring.
    case error

    /// - Parameter turnEnd: severity of the turn-end explanation on screen (nil = none). Only colours a LISTENING orb
    ///   that is not speaking: any new activity takes over immediately.
    public static func resolve(state: SessionState, speaking: Bool, reflexActive: Bool,
                               turnEnd: TurnEndSeverity? = nil) -> OrbMood {
        if state == .listening, !speaking, !reflexActive, let turnEnd {
            switch turnEnd {
            case .question: return .needsYou
            case .stopped: return .stopped
            case .error: return .error
            case .info: break
            }
        }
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
        case .idle, .paused, .stopped: return 0.15
        case .needsYou: return 0.3
        case .error: return 0.45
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
