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

// MARK: - v1.4 Hermes / autonomous accents

/// Source pill shown beside the orb when the run on screen was not started by the person at this Mac.
public enum OrbSourceBadge {
    public static func label(for source: TaskSource?) -> String? {
        switch source {
        case .hermesCli, .hermesWebui, .mcp: return "Hermes Task"
        case .hermesCron: return "Hermes Cron · Autonomous"
        case .user, nil: return nil
        }
    }
}

/// Small chips around the orb, in priority order. Purely decorative inputs: none of them can move the orb.
public struct OrbAccents: Equatable, Sendable {
    public enum Tone: String, Equatable, Sendable { case amber, red, emerald }

    public struct Chip: Equatable, Sendable {
        public var text: String
        public var tone: Tone
        public init(text: String, tone: Tone) {
            self.text = text
            self.tone = tone
        }
    }

    public static let takenOverText = "Taken over — returned to you"
    public static let hermesOfflineText = "Hermes offline · Screen control active"
    public static let rateLimitedText = "OpenRouter busy · Clicks prioritized"

    /// "Hermes Task" / "Hermes Cron · Autonomous".
    public var sourceBadge: String?
    public var chips: [Chip] = []
    /// Running background jobs (emerald/gold ring + count dot when > 0).
    public var activeJobs: Int = 0
    /// Mean job progress 0…1, nil = indeterminate (the ring sweeps instead).
    public var jobProgress: Double?

    public init(sourceBadge: String? = nil, chips: [Chip] = [], activeJobs: Int = 0, jobProgress: Double? = nil) {
        self.sourceBadge = sourceBadge
        self.chips = chips
        self.activeJobs = activeJobs
        self.jobProgress = jobProgress
    }

    public var isEmpty: Bool { sourceBadge == nil && chips.isEmpty }

    /// - Parameters:
    ///   - autonomousSource: origin of the run on screen (only shown while it is running).
    ///   - lockoutRemainingS: seconds left in the post-stop lockout after a human takeover.
    ///   - micPause: why the hands-free mic is paused, if it is.
    public static func resolve(autonomousSource: TaskSource?, hermesEnabled: Bool, hermes: HermesHealthState,
                               lockoutRemainingS: Int?, micPause: MicPauseReason?, activeJobs: Int,
                               jobProgress: Double?) -> OrbAccents {
        var chips: [Chip] = []
        if lockoutRemainingS != nil { chips.append(Chip(text: takenOverText, tone: .red)) }
        if micPause == .otherMicActive { chips.append(Chip(text: MicPauseReason.otherMicActive.caption, tone: .amber)) }
        if hermesEnabled {
            if hermes.available == false {
                chips.append(Chip(text: hermesOfflineText, tone: .amber))
            } else if hermes.rateLimited {
                chips.append(Chip(text: rateLimitedText, tone: .amber))
            }
        }
        let badge = lockoutRemainingS == nil ? OrbSourceBadge.label(for: autonomousSource) : nil
        return OrbAccents(sourceBadge: badge, chips: chips, activeJobs: activeJobs, jobProgress: jobProgress)
    }
}

/// Autonomous (Hermes CLI / WebUI / cron / MCP) desktop runs: when the orb wakes and how hard takeover is armed.
public enum AutonomousRunPolicy {
    /// The daemon is driving the desktop for someone other than the person at this Mac.
    public static func isRunning(state: SessionState, source: TaskSource?) -> Bool {
        guard source?.isAutonomous == true else { return false }
        return state == .thinking || state == .acting || state == .guiding
    }

    /// An autonomous run reached an app with no local session: wake the orb (visible, source pill) and start capture,
    /// but never the microphone. Position is not part of the decision: the orb stays where the user left it.
    public static func wakesFromIdle(localState: SessionState, incoming: SessionState, source: TaskSource?) -> Bool {
        !localState.isActive && incoming.isActive && source?.isAutonomous == true
    }

    /// The orb is on screen for a session, for an autonomous run, or as the standby orb.
    public static func orbVisible(sessionActive: Bool, showWhenIdle: Bool, autonomousActive: Bool) -> Bool {
        sessionActive || showWhenIdle || autonomousActive
    }
}

/// Which takeover paths the global event tap arms. Human always wins: during an autonomous run every physical input
/// (>12 pt move, click, typing) takes over in any state and mode, and Esc × 2 always kills.
public struct TakeoverArming: Equatable, Sendable {
    public var mouse: Bool
    public var keyboard: Bool
    public var kill: Bool

    public init(mouse: Bool, keyboard: Bool, kill: Bool) {
        self.mouse = mouse
        self.keyboard = keyboard
        self.kill = kill
    }

    public static func resolve(state: SessionState, mode: SessionMode, reflexActive: Bool, autonomous: Bool) -> TakeoverArming {
        if autonomous { return TakeoverArming(mouse: true, keyboard: true, kill: true) }
        return TakeoverArming(mouse: (state.armsMouseTakeover || reflexActive) && mode == .act, keyboard: false,
                              kill: state.isActive || reflexActive)
    }
}
