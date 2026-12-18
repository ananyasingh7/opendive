// ABOUTME: Pure state machine behind the live voice caption chip above the pill: Listening… → Transcribing… → Heard "…",
// ABOUTME: plus muted / no mic signal / voice models not ready / mic unavailable statuses, and why a turn ended
// ABOUTME: (Needs your answer / Stopped / error) so OpenDive never goes quiet without saying why. Time is injected for tests.

import Foundation

public enum VoiceCaption: Equatable, Sendable {
    case hidden
    /// Speech currently detected (daemon VAD, or local level when VAD is absent).
    case listening
    /// Speech ended or interim STT text arrived; associated value is the partial text ("" when none yet).
    case transcribing(String)
    /// Final understood utterance.
    case heard(String)
    /// OpenDive is working on the command: live status ("Thinking…", "Opening Calendar…", "Speaking…") plus the
    /// recognized command, so the user always sees that they were heard and that something is happening.
    case working(status: String, heard: String?)
    case muted
    /// Mic running but delivering all-zero samples.
    case noInput
    case modelsNotReady(String)
    case micUnavailable(String)
    /// The model asked the user something; stays until they speak, type or dismiss it.
    case needsYou(String)
    /// A turn ended (finished reply with voice off, stopped, interrupted or failed): why, plus an optional next step.
    case stopped(reason: TurnEndReason, text: String, hint: String?, status: TurnOutcomePayload.Status? = nil)
    /// The daemon connection dropped mid-session (it restarts and reconnects on its own).
    case backendDown(String)
    /// v1.4 presence gate closed the hands-free mic (listening window, screen lock, display sleep, a call).
    case micPaused(String)

    public var isVisible: Bool { self != .hidden }

    /// A turn-end explanation the user can dismiss.
    public var isTurnEndNotice: Bool {
        switch self {
        case .needsYou, .stopped: return true
        default: return false
        }
    }

    /// Orb cue for this caption (nil = the session state decides alone). A lost backend reads as an error.
    public var turnEndSeverity: TurnEndSeverity? {
        switch self {
        case .needsYou: return .question
        case .stopped(let reason, _, _, let status): return status.map(Self.severity(of:)) ?? reason.severity
        case .backendDown: return .error
        default: return nil
        }
    }

    static func severity(of status: TurnOutcomePayload.Status) -> TurnEndSeverity {
        switch status {
        case .completed: return .info
        case .needsInput: return .question
        case .failed: return .error
        case .partial, .blocked, .cancelled, .interrupted: return .stopped
        }
    }
}

public struct VoiceCaptionTracker: Sendable {
    public static let heardHold: TimeInterval = 4
    /// meterLevel threshold (~-39 dBFS) for local speech detection when the daemon VAD is silent.
    public static let localSpeechLevel: Float = 0.42
    public static let speechHangover: TimeInterval = 0.6
    public static let minimumUtterance: TimeInterval = 0.3
    public static let daemonVADFreshness: TimeInterval = 1.0
    public static let transcribingTimeout: TimeInterval = 6
    public static let silentInputGrace: TimeInterval = 3

    public var muted = false
    /// Set while the daemon connection is down during a session; outranks everything but a mic failure.
    public var backendDown: String?
    /// Presence gate text while the hands-free mic is paused (nil = not paused).
    public var micPaused: String?
    public var models: ModelsStatusPayload?
    /// Label of the action being executed (nil → generic "Thinking…" / "Working…").
    public var activity: String?
    /// OpenDive's own TTS is audible.
    public var assistantSpeaking = false

    private var micRunningSince: Date?
    private var micError: String?
    private var lastAudibleInput: Date?
    private var lastLocalSpeech: Date?
    private var lastDaemonVAD: Date?
    private var daemonSpeaking = false
    private var speechStartedAt: Date?
    private var speechLastActiveAt: Date?
    private var speechEndedAt: Date?
    private var partial: (text: String, at: Date)?
    private var heard: (text: String, at: Date)?
    private var turnEnd: (notice: TurnEndNotice, at: Date)?

    public init() {}

    // MARK: Inputs

    public mutating func micStarted(at now: Date) {
        micRunningSince = now
        micError = nil
        lastAudibleInput = nil
    }

    public mutating func micStopped() {
        micRunningSince = nil
    }

    public mutating func micFailed(_ message: String) {
        micRunningSince = nil
        micError = message
    }

    /// Local tap RMS (linear), ~30 Hz.
    public mutating func observeLocal(rms: Float, at now: Date) {
        if !PCMCodec.isDigitalSilence(rms: rms) { lastAudibleInput = now }
        if PCMCodec.meterLevel(rms: rms) >= Self.localSpeechLevel { lastLocalSpeech = now }
        updateSpeechEdges(at: now)
    }

    /// Daemon `audio.level`; `is_speaking` (Silero VAD) is authoritative while it keeps arriving.
    public mutating func observeDaemon(isSpeaking: Bool?, at now: Date) {
        guard let isSpeaking else { return }
        lastDaemonVAD = now
        daemonSpeaking = isSpeaking
        updateSpeechEdges(at: now)
    }

    /// `audio.stt_transcript`.
    public mutating func observeTranscript(text: String, final: Bool, at now: Date) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if final {
            partial = nil
            speechEndedAt = nil
            heard = trimmed.isEmpty ? nil : (trimmed, now)
            if !trimmed.isEmpty { turnEnd = nil } // the user's words replace the explanation
        } else if !trimmed.isEmpty {
            partial = (trimmed, now)
            if !Self.isPlaceholder(trimmed) { turnEnd = nil }
        }
    }

    /// The daemon's "Listening…" / "Transcribing…" status strings are not the user's words.
    static func isPlaceholder(_ text: String) -> Bool {
        ["Listening…", "Listening...", "Transcribing…", "Transcribing..."].contains(text)
    }

    /// A turn just ended (THINKING/ACTING → LISTENING); `notice` nil clears any previous one.
    public mutating func observeTurnEnd(_ notice: TurnEndNotice?, at now: Date) {
        turnEnd = notice.map { ($0, now) }
        // The explanation replaces the echo of the command that started the turn.
        if notice != nil { heard = nil }
    }

    /// User dismissed the notice, typed a command, or pressed Esc.
    public mutating func dismissTurnEnd() {
        turnEnd = nil
    }

    public var activeTurnEnd: TurnEndNotice? { turnEnd?.notice }

    public mutating func reset() {
        self = VoiceCaptionTracker()
    }

    public func isSpeaking(at now: Date) -> Bool {
        if let lastDaemonVAD, now.timeIntervalSince(lastDaemonVAD) <= Self.daemonVADFreshness {
            return daemonSpeaking
        }
        guard let lastLocalSpeech else { return false }
        return now.timeIntervalSince(lastLocalSpeech) <= Self.speechHangover
    }

    /// Length of the utterance in progress (0 when not speaking). Used to auto-resume a paused session on a new
    /// voice command without reacting to single keyboard clacks or coughs.
    public func currentUtteranceDuration(at now: Date) -> TimeInterval {
        guard isSpeaking(at: now), let started = speechStartedAt else { return 0 }
        return now.timeIntervalSince(started)
    }

    private mutating func updateSpeechEdges(at now: Date) {
        let speaking = isSpeaking(at: now)
        if speaking {
            if speechStartedAt == nil { speechStartedAt = now }
            speechLastActiveAt = now
            speechEndedAt = nil
        } else if let started = speechStartedAt {
            // Length is measured to the last speaking sample, not to detection time (which includes the hangover).
            let length = (speechLastActiveAt ?? started).timeIntervalSince(started)
            speechStartedAt = nil
            speechLastActiveAt = nil
            if length >= Self.minimumUtterance { speechEndedAt = now }
        }
    }

    // MARK: Output

    /// Computes the caption, expiring stale state. `heard` persists for 4 s, or while THINKING/ACTING.
    public mutating func caption(at now: Date, state: SessionState) -> VoiceCaption {
        guard state.isActive else { return .hidden }
        if let micError { return .micUnavailable(micError) }
        if let backendDown { return .backendDown(backendDown) }

        if let p = partial, now.timeIntervalSince(p.at) > Self.transcribingTimeout { partial = nil }
        if let ended = speechEndedAt, now.timeIntervalSince(ended) > Self.transcribingTimeout { speechEndedAt = nil }
        let working = state == .thinking || state == .acting
        if working { turnEnd = nil } // a new turn started
        if let t = turnEnd, let hold = t.notice.hold, now.timeIntervalSince(t.at) > hold { turnEnd = nil }
        if let h = heard, now.timeIntervalSince(h.at) > Self.heardHold, !working, !assistantSpeaking { heard = nil }

        let modelsReady = models?.allReady ?? true
        if working {
            // A new partial means the user is talking over the work (AEC on): show that, else the live status.
            if let partial, !muted { return .transcribing(partial.text) }
            let status = activity ?? (state == .thinking ? WorkingStatus.thinking : WorkingStatus.working)
            return .working(status: status, heard: heard?.text)
        }
        // Live words win over a stale explanation; otherwise the explanation wins over everything idle.
        if let partial, !muted, !Self.isPlaceholder(partial.text) { return .transcribing(partial.text) }
        if let t = turnEnd {
            if t.notice.severity == .question { return .needsYou(t.notice.text) }
            return .stopped(reason: t.notice.reason, text: t.notice.text, hint: t.notice.hint, status: t.notice.status)
        }
        if let micPaused { return .micPaused(micPaused) }
        if muted { return heard.map { .heard($0.text) } ?? .muted }
        if let partial { return .transcribing(partial.text) }
        if isSpeaking(at: now) { return .listening }
        if speechEndedAt != nil, modelsReady { return .transcribing("") }
        if assistantSpeaking { return .working(status: WorkingStatus.speaking, heard: heard?.text) }
        if let heard { return .heard(heard.text) }
        if let models, !models.allReady { return .modelsNotReady(Self.modelsText(models)) }
        if let since = micRunningSince, now.timeIntervalSince(lastAudibleInput ?? since) > Self.silentInputGrace {
            return .noInput
        }
        return .hidden
    }

    static func modelsText(_ models: ModelsStatusPayload) -> String {
        if models.downloading {
            if let progress = models.progress { return "Voice models downloading · \(Int((progress * 100).rounded()))%" }
            return "Voice models downloading…"
        }
        return "Voice models not installed — type instead"
    }
}
