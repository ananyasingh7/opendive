// ABOUTME: Voice barge-in while the TTS echo gate silences the mic (no AEC): learns the speaker-bleed level during playback
// ABOUTME: and fires once when the user's own speech stays well above it (adaptive threshold + sustain), never on bleed.

import Foundation

public struct BargeInDetector: Sendable, Equatable {
    /// Absolute floor (linear RMS). Close-mic speech is typically 0.03–0.3; AirPods bleed into a desk mic ≈ 0.001–0.01.
    public var absoluteFloor: Float = 0.035
    /// Speech must exceed this multiple of the learned bleed level.
    public var bleedRatio: Float = 3.5
    /// Continuous loud time required (rejects coughs, key clacks, plosive bursts in the TTS itself).
    public var sustain: TimeInterval = 0.28
    /// A single quieter block (between syllables) does not reset the run unless it lasts longer than this.
    public var dropoutTolerance: TimeInterval = 0.09
    /// Bleed is learned for this long after playback starts before barge-in may fire (loudness ramp of the first word).
    public var warmup: TimeInterval = 0.25

    /// Bleed is never learned above this (threshold ≤ ~0.21): close-mic speech must always be able to win.
    public static let maxLearnedBleed: Float = 0.06

    /// Below this the bleed estimate is considered untrained.
    static let trainedBleed: Float = 0.0005

    public private(set) var bleedLevel: Float = 0
    private var gatingSince: TimeInterval?
    private var loudSince: TimeInterval?
    private var lastLoudAt: TimeInterval?
    private var fired = false

    public init() {}

    /// Level that the current block must exceed to count as the user speaking.
    public var threshold: Float { max(absoluteFloor, bleedLevel * bleedRatio) }

    /// Feed one mic block measured while the echo gate is closed. Returns true exactly once per gated stretch, when the
    /// user is talking over the assistant. `now` is a monotonic time in seconds.
    public mutating func observeGated(rms: Float, now: TimeInterval) -> Bool {
        guard rms.isFinite, !fired else { return false }
        if gatingSince == nil { gatingSince = now }
        if let start = gatingSince, now - start < warmup {
            // Warm-up (first TTS word): learn the bleed but never fire. Loud blocks only count as bleed while the detector
            // is untrained (first reply on this route); later the user's voice at reply start must not raise the bar.
            if rms <= threshold || bleedLevel < Self.trainedBleed {
                let rate: Float = rms > bleedLevel ? 0.25 : 0.05
                bleedLevel = min(Self.maxLearnedBleed, bleedLevel + (rms - bleedLevel) * rate)
            }
            return false
        }
        let loud = rms > threshold
        if loud {
            if loudSince == nil { loudSince = now }
            lastLoudAt = now
        } else {
            // Learn the bleed only from blocks that are not (yet) speech: fast-ish attack, slow release.
            let rate: Float = rms > bleedLevel ? 0.25 : 0.05
            bleedLevel = min(Self.maxLearnedBleed, bleedLevel + (rms - bleedLevel) * rate)
            if let lastLoudAt, now - lastLoudAt > dropoutTolerance {
                loudSince = nil
                self.lastLoudAt = nil
            }
        }
        guard let loudSince, now - loudSince >= sustain else { return false }
        fired = true
        return true
    }

    /// The gate opened (playback ended or was flushed): next gated stretch starts fresh but keeps the learned bleed,
    /// which is a property of the room/route rather than of one reply.
    public mutating func gateOpened() {
        gatingSince = nil
        loudSince = nil
        lastLoudAt = nil
        fired = false
    }

    /// Audio route changed: forget the bleed level too.
    public mutating func reset() {
        self = BargeInDetector()
    }
}

/// After a user interrupt, audio frames already in flight from the daemon must not restart speech. Frames are dropped
/// until the TTS stream has been quiet for `quietGap` (a new reply only starts after STT + LLM, far longer than that).
public struct TTSInterruptLatch: Sendable, Equatable {
    public static let quietGap: TimeInterval = 0.35

    private var latchedAt: TimeInterval?
    private var lastDroppedAt: TimeInterval?

    public init() {}

    public var isLatched: Bool { latchedAt != nil }

    public mutating func interrupt(now: TimeInterval) {
        latchedAt = now
        lastDroppedAt = now
    }

    /// A TTS chunk arrived: returns true when it must be played, false when it belongs to the interrupted reply.
    public mutating func admit(now: TimeInterval) -> Bool {
        guard latchedAt != nil, let last = lastDroppedAt else { return true }
        if now - last >= Self.quietGap {
            latchedAt = nil
            lastDroppedAt = nil
            return true
        }
        lastDroppedAt = now
        return false
    }
}
