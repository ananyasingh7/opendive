// ABOUTME: Turns a daemon turn end (state.changed reason + optional message/needs_input + the turn's assistant text) into
// ABOUTME: the visible explanation the whisper caption and orb show, so a turn never ends silently. Pure and table-tested.

import Foundation

/// Why a turn ended, as the daemon reports it in `state.changed.reason` when leaving THINKING/ACTING.
public enum TurnEndReason: Equatable, Sendable {
    /// The model finished normally (`speech_finished`, `turn_complete`, `done`, …).
    case finished
    /// The model is waiting for the user's answer (`needs_input`).
    case needsInput
    case actionLimit
    case bargeIn
    case offTargetLimit
    case networkError
    case modelError
    case requestFailed
    case unexpectedError
    // v1.3 `turn.outcome` codes.
    case noProgress
    case loopDetected
    case actionTimeout
    case missingFrame
    case userOverride
    case spendCap
    /// Anything else, kept verbatim so the user still sees something specific.
    case other(String)

    public init(raw: String?) {
        switch raw?.trimmingCharacters(in: .whitespaces).lowercased() ?? "" {
        case "speech_finished", "turn_complete", "turn_completed", "done", "completed", "finished", "reply", "answered", "ok":
            self = .finished
        case "needs_input", "awaiting_input", "question": self = .needsInput
        case "action_limit": self = .actionLimit
        case "barge_in", "user_barge_in": self = .bargeIn
        case "off_target_limit": self = .offTargetLimit
        case "network_error": self = .networkError
        case "model_error": self = .modelError
        case "request_failed": self = .requestFailed
        case "unexpected_error", "error", "": self = .unexpectedError
        case "no_progress": self = .noProgress
        case "loop_detected": self = .loopDetected
        case "action_timeout": self = .actionTimeout
        case "missing_frame": self = .missingFrame
        case "user_override": self = .userOverride
        case "spend_cap", "spend_cap_reached": self = .spendCap
        case let other: self = .other(other)
        }
    }

    public var severity: TurnEndSeverity {
        switch self {
        case .finished: return .info
        case .needsInput: return .question
        case .actionLimit, .bargeIn, .offTargetLimit, .other, .noProgress, .loopDetected, .userOverride, .spendCap: return .stopped
        case .networkError, .modelError, .requestFailed, .unexpectedError, .actionTimeout, .missingFrame: return .error
        }
    }

    /// Shown when the daemon sent no explanation of its own.
    public var fallbackText: String {
        switch self {
        case .finished: return "Done."
        case .needsInput: return "Waiting for your answer."
        case .actionLimit: return "Stopped after reaching the step limit without confirming the result."
        case .bargeIn: return "Stopped — go ahead."
        case .offTargetLimit: return "Stopped: clicks kept landing outside the app's window."
        case .networkError: return "Couldn't reach the model (network problem). Say it again."
        case .modelError: return "The model returned an error. Try again or rephrase."
        case .requestFailed: return "The request to the model failed. Say it again."
        case .unexpectedError: return "Something went wrong reaching the model. Say it again."
        case .noProgress: return "Stopped: the last steps made no visible progress."
        case .loopDetected: return "Stopped: I was repeating the same steps."
        case .actionTimeout: return "An action took too long to finish."
        case .missingFrame: return "Couldn't get a fresh view of the screen."
        case .userOverride: return "Stopped — you took over."
        case .spendCap: return "Stopped: the session spend cap was reached."
        case .other(let raw): return "Stopped (\(raw.replacingOccurrences(of: "_", with: " "))). Say it again or add detail."
        }
    }

    /// Next-step hint shown under the explanation.
    public var hint: String? {
        switch self {
        case .actionLimit: return "Say \u{201C}continue\u{201D} or add detail."
        case .offTargetLimit: return "Bring the app to the front, then try again."
        case .noProgress, .loopDetected: return "Add detail or show me where to start."
        case .spendCap: return "Raise the cap in Settings to continue."
        default: return nil
        }
    }
}

public enum TurnEndSeverity: String, Equatable, Sendable {
    /// A normal reply (shown as text when voice responses are off).
    case info
    /// The model asked the user something.
    case question
    /// The turn stopped before finishing.
    case stopped
    case error
}

/// The explanation shown after a turn ends.
public struct TurnEndNotice: Equatable, Sendable {
    public var reason: TurnEndReason
    public var text: String
    public var hint: String?
    public var severity: TurnEndSeverity
    /// v1.3 `turn.outcome.status`, when the daemon sent one (drives the chip's title / icon / tint).
    public var status: TurnOutcomePayload.Status?

    /// Seconds a notice stays up; nil = until the user speaks, types or dismisses it.
    public static let holdSeconds: TimeInterval = 12
    public static let bargeInHoldSeconds: TimeInterval = 6
    public var hold: TimeInterval? {
        switch severity {
        case .question: return nil
        case .info, .stopped, .error:
            let brief = reason == .bargeIn || status == .interrupted || status == .cancelled
            return brief ? Self.bargeInHoldSeconds : Self.holdSeconds
        }
    }

    public init(reason: TurnEndReason, text: String, hint: String? = nil, severity: TurnEndSeverity? = nil,
                status: TurnOutcomePayload.Status? = nil) {
        self.reason = reason
        self.text = text
        self.hint = hint
        self.severity = severity ?? reason.severity
        self.status = status
    }

    /// v1.3: the daemon's own verdict for the turn. Its message replaces every synthesized text; nil only for a
    /// completed turn the user already heard (voice on).
    public static func make(outcome: TurnOutcomePayload, ttsEnabled: Bool) -> TurnEndNotice? {
        let reason = TurnEndReason(raw: outcome.code)
        let status = outcome.statusValue
        let message = clean(outcome.message)
        let severity: TurnEndSeverity
        switch status {
        case .completed?: severity = .info
        case .needsInput?: severity = .question
        case .failed?: severity = .error
        case .partial?, .blocked?, .cancelled?, .interrupted?: severity = .stopped
        case nil: severity = reason.severity
        }
        if severity == .info, ttsEnabled { return nil }
        let text = message ?? (status == .completed ? "Done." : reason.fallbackText)
        return TurnEndNotice(reason: status == .needsInput ? .needsInput : reason, text: text,
                             hint: outcomeHint(outcome, status: status, reason: reason), severity: severity, status: status)
    }

    /// "Done: Clock face · Left: Two hands" for partial turns, else the reason's next step (+ "Say it again." when
    /// the daemon says a retry can work).
    static func outcomeHint(_ outcome: TurnOutcomePayload, status: TurnOutcomePayload.Status?, reason: TurnEndReason) -> String? {
        func list(_ items: [String]) -> String? {
            let cleaned = items.compactMap { clean($0) }
            guard !cleaned.isEmpty else { return nil }
            let shown = cleaned.prefix(3).joined(separator: ", ")
            return cleaned.count > 3 ? shown + " +\(cleaned.count - 3)" : shown
        }
        switch status {
        case .partial?:
            let parts = [list(outcome.completed).map { "Done: \($0)" }, list(outcome.remaining).map { "Left: \($0)" }].compactMap { $0 }
            let summary = parts.isEmpty ? nil : parts.joined(separator: " · ")
            let next = outcome.retryable ? "Say \u{201C}continue\u{201D} to finish." : nil
            let joined = [summary, next].compactMap { $0 }.joined(separator: "  ")
            return joined.isEmpty ? reason.hint : joined
        case .failed?, .blocked?:
            return reason.hint ?? (outcome.retryable ? "Say it again to retry." : nil)
        case .completed?, .needsInput?, .cancelled?, .interrupted?, nil:
            return status == nil ? reason.hint : nil
        }
    }

    /// What to show for a turn that just ended; nil when nothing needs saying (a reply the user already heard).
    /// - Parameters:
    ///   - message: daemon `state.changed.message` (preferred explanation, P23).
    ///   - needsInput: daemon `state.changed.needs_input` (P23).
    ///   - assistantText: the last non-empty assistant text of this turn (a `speak` reply or the daemon's stop summary).
    ///   - ttsEnabled: voice responses on — then a normal spoken reply needs no caption.
    public static func make(rawReason: String?, message: String?, needsInput: Bool?, assistantText: String?,
                            ttsEnabled: Bool) -> TurnEndNotice? {
        var reason = TurnEndReason(raw: rawReason)
        let spoken = clean(message) ?? clean(assistantText)
        if needsInput == true || (reason == .finished && spoken.map(isQuestion) == true) { reason = .needsInput }

        switch reason {
        case .finished:
            // Heard aloud already; only show it as text when voice responses are off.
            if ttsEnabled { return nil }
            return TurnEndNotice(reason: .finished, text: spoken ?? reason.fallbackText)
        case .bargeIn:
            return TurnEndNotice(reason: .bargeIn, text: reason.fallbackText)
        case _ where reason.severity == .error:
            // Earlier assistant text of a failed turn is not the explanation; only the daemon's message is.
            return TurnEndNotice(reason: reason, text: clean(message) ?? reason.fallbackText, hint: reason.hint)
        default:
            return TurnEndNotice(reason: reason, text: spoken ?? reason.fallbackText, hint: reason.hint)
        }
    }

    static func clean(_ text: String?) -> String? {
        guard let t = text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    /// A reply with a sentence ending in "?" is waiting for the user (a "?" inside a URL query is not).
    static func isQuestion(_ text: String) -> Bool {
        text.range(of: #"\?(\s|$|["”'’)\]])"#, options: .regularExpression) != nil
    }
}
