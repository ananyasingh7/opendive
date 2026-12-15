// ABOUTME: Canonical session state enum (docs/IPC_CONTRACT.md §4) plus UI-facing helpers.
// ABOUTME: The daemon is the source of truth; the app only applies optimistic local transitions for kill/takeover.

import Foundation

public enum SessionState: String, Codable, Sendable, CaseIterable {
    case idle = "IDLE"
    case listening = "LISTENING"
    case thinking = "THINKING"
    case acting = "ACTING"
    case guiding = "GUIDING"
    case pausedUserTakeover = "PAUSED_USER_TAKEOVER"
    case countdownBuffer = "COUNTDOWN_BUFFER"
    case awaitingConfirmation = "AWAITING_CONFIRMATION"

    /// Sentence-case label used by the pill and menu bar (matches mockups/index.html).
    public var label: String {
        switch self {
        case .idle: return "Idle"
        case .listening: return "Listening"
        case .thinking: return "Thinking"
        case .acting: return "Acting"
        case .guiding: return "Guiding"
        case .pausedUserTakeover: return "Paused"
        case .countdownBuffer: return "Countdown"
        case .awaitingConfirmation: return "Confirm"
        }
    }

    public var isActive: Bool { self != .idle }

    /// States in which physical mouse input triggers PAUSED_USER_TAKEOVER.
    /// Only ACTING, i.e. while OpenDive is actually driving the cursor/keyboard. Arming in THINKING meant merely moving
    /// the mouse while the model was planning paused the session and discarded the reply (live-test "nothing worked").
    /// COUNTDOWN_BUFFER is gone with the safety gates (and arming there dismissed the HUD as the user reached for it).
    public var armsMouseTakeover: Bool {
        self == .acting
    }

    /// Semantic accent family used for the edge glow, status dot, and waveform.
    public var accent: StateAccent {
        switch self {
        case .idle: return .muted
        case .listening: return .listen
        case .thinking, .acting: return .act
        case .guiding: return .guide
        case .pausedUserTakeover: return .paused
        case .countdownBuffer, .awaitingConfirmation: return .confirm
        }
    }
}

public enum StateAccent: Sendable, Equatable {
    case muted, listen, act, guide, paused, confirm
}
