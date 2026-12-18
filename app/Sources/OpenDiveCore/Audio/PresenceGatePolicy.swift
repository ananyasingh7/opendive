// ABOUTME: Pure hands-free mic gating: the listening window (auto-pause after N idle seconds) and the hard presence gates
// ABOUTME: (screen locked, display asleep, another app on the mic). The coordinator feeds events and applies the effects.

import Foundation

/// Why the hands-free mic is closed right now.
public enum MicPauseReason: String, Equatable, Sendable {
    /// No accepted command for the listening window; reopens only on an explicit wake (hotkey, Fn, orb, typed command).
    case listeningWindow = "listening_window"
    case screenLocked = "screen_locked"
    case displayAsleep = "display_asleep"
    /// Another process is capturing the mic (a call): reopens on its own when the call ends.
    case otherMicActive = "other_mic_active"

    /// Caption / chip text.
    public var caption: String {
        switch self {
        case .otherMicActive: return "On a call — mic paused"
        case .listeningWindow, .screenLocked, .displayAsleep: return "Mic paused · ⌥⇧Space or hold Fn to talk"
        }
    }

    /// Only the call gate lifts by itself; the others wait for the person to come back and say so.
    public var reopensAutomatically: Bool { self == .otherMicActive }
}

/// What the coordinator must do after an event.
public enum PresenceEffect: Equatable, Sendable {
    /// Stop hands-free capture (falling earcon for the listening window).
    case closeMic(MicPauseReason)
    /// Restart capture (rising earcon).
    case reopenMic
    /// Send `presence.update` with these values.
    case report(PresenceUpdatePayload)
}

public struct PresenceGatePolicy: Equatable, Sendable {
    /// Picker options (seconds); 0 = Off.
    public static let windowOptions = [15, 45, 120, 0]
    public static let defaultWindowS = 45

    // Settings.
    public var windowSeconds: Int
    /// Ambient gate off = classic always-listening: no window and no presence gates.
    public var ambientGateEnabled: Bool
    /// Push-to-talk: the mic only streams while Fn is held, so the listening window never applies.
    public var pttEnabled: Bool

    // Signals.
    public private(set) var sessionActive = false
    public private(set) var screenLocked = false
    public private(set) var displayAsleep = false
    public private(set) var otherMicActive = false
    /// A foreground task (THINKING/ACTING/GUIDING), an autonomous run, or our own speech: the window is paused.
    public private(set) var busy = false
    /// Last accepted command, session start, wake, or the end of a busy stretch.
    public private(set) var lastActivity: Date?
    public private(set) var windowExpired = false

    /// Snaps a stored / CLI value to the nearest offered option (≤ 0 = Off).
    public static func snapWindow(_ value: Double) -> Int {
        guard value > 0 else { return 0 }
        let options = windowOptions.filter { $0 > 0 }
        return options.min { abs(Double($0) - value) < abs(Double($1) - value) } ?? defaultWindowS
    }

    public init(windowSeconds: Int = defaultWindowS, ambientGateEnabled: Bool = true, pttEnabled: Bool = false) {
        self.windowSeconds = max(0, windowSeconds)
        self.ambientGateEnabled = ambientGateEnabled
        self.pttEnabled = pttEnabled
    }

    /// The gate that currently keeps the mic closed (most specific first), nil = mic open.
    public var pauseReason: MicPauseReason? {
        guard sessionActive, ambientGateEnabled else { return nil }
        if screenLocked { return .screenLocked }
        if displayAsleep { return .displayAsleep }
        if otherMicActive { return .otherMicActive }
        if windowExpired { return .listeningWindow }
        return nil
    }

    public var micOpen: Bool { pauseReason == nil }

    var windowApplies: Bool { ambientGateEnabled && !pttEnabled && windowSeconds > 0 }

    // MARK: Events

    public mutating func sessionStarted(at now: Date) -> [PresenceEffect] {
        sessionActive = true
        windowExpired = false
        busy = false
        lastActivity = now
        return pauseReason.map { [.closeMic($0)] } ?? []
    }

    public mutating func sessionEnded() {
        sessionActive = false
        windowExpired = false
        busy = false
        lastActivity = nil
    }

    /// An accepted utterance or typed command: the window restarts.
    public mutating func commandAccepted(at now: Date) {
        lastActivity = now
    }

    /// Hotkey / Fn / orb / typed command while the mic is paused. Reopens unless a hard gate still holds.
    public mutating func wake(at now: Date) -> [PresenceEffect] {
        let before = pauseReason
        windowExpired = false
        lastActivity = now
        guard before != nil, pauseReason == nil else { return [] }
        return [.reopenMic, .report(PresenceUpdatePayload(listeningWindowExpired: false, tsMs: now.epochMs))]
    }

    /// Foreground work started / ended. The window is frozen while busy and restarts from the moment work ends.
    public mutating func setBusy(_ value: Bool, at now: Date) {
        guard value != busy else { return }
        busy = value
        if !value { lastActivity = now }
    }

    public mutating func setScreenLocked(_ value: Bool, at now: Date) -> [PresenceEffect] {
        guard value != screenLocked else { return [] }
        return transition(at: now, report: PresenceUpdatePayload(screenLocked: value, tsMs: now.epochMs)) { $0.screenLocked = value }
    }

    public mutating func setDisplayAsleep(_ value: Bool, at now: Date) -> [PresenceEffect] {
        guard value != displayAsleep else { return [] }
        return transition(at: now, report: PresenceUpdatePayload(displayAsleep: value, tsMs: now.epochMs)) { $0.displayAsleep = value }
    }

    public mutating func setOtherMicActive(_ value: Bool, at now: Date) -> [PresenceEffect] {
        guard value != otherMicActive else { return [] }
        return transition(at: now, report: PresenceUpdatePayload(otherMicActive: value, tsMs: now.epochMs)) { $0.otherMicActive = value }
    }

    /// Periodic check (the coordinator's 5 Hz caption tick). Expires the window once.
    public mutating func tick(at now: Date) -> [PresenceEffect] {
        guard sessionActive, windowApplies, !busy, !windowExpired, let last = lastActivity,
              now.timeIntervalSince(last) >= Double(windowSeconds) else { return [] }
        let wasOpen = micOpen
        windowExpired = true
        let report = PresenceEffect.report(PresenceUpdatePayload(listeningWindowExpired: true, tsMs: now.epochMs))
        return wasOpen ? [.closeMic(.listeningWindow), report] : [report]
    }

    /// Seconds until the window closes the mic (nil when it does not apply or is frozen).
    public func secondsRemaining(at now: Date) -> Double? {
        guard sessionActive, windowApplies, !busy, !windowExpired, let last = lastActivity else { return nil }
        return max(0, Double(windowSeconds) - now.timeIntervalSince(last))
    }

    private mutating func transition(at now: Date, report: PresenceUpdatePayload,
                                     _ change: (inout PresenceGatePolicy) -> Void) -> [PresenceEffect] {
        let before = pauseReason
        change(&self)
        let after = pauseReason
        var effects: [PresenceEffect] = []
        if before == nil, let after {
            effects.append(.closeMic(after))
        } else if let before, after == nil, before.reopensAutomatically {
            lastActivity = now // back from a call: a fresh window
            effects.append(.reopenMic)
        } else if before != nil, after == nil {
            // Unlocked / display woke: with a listening window the mic stays paused until the person asks for it.
            if windowApplies { windowExpired = true } else { effects.append(.reopenMic) }
        }
        effects.append(.report(report))
        return effects
    }
}
