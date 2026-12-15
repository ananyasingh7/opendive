// ABOUTME: Decides when mic PCM must be replaced by silence because OpenDive's own TTS is audible and there is no
// ABOUTME: echo cancellation (Bluetooth/AirPods, aec=false): from first scheduled buffer until real playback drain + tail.

import Foundation

public struct TTSEchoGate: Sendable {
    /// Room/earbud echo still decaying after the last sample is rendered. Also the floor of `effectiveTail`.
    public static let tail: TimeInterval = 0.3
    /// Acoustic decay budget added on top of the measured output latency.
    public static let acousticDecay: TimeInterval = 0.15
    /// If playback callbacks never arrive (device vanished), open the gate this long after the expected end.
    public static let lostCallbackGrace: TimeInterval = 1.5

    /// With working AEC the mic stays full-duplex so the user can barge in by voice.
    public var aecActive = false
    /// Render → audible delay of the output route (AVAudioOutputNode.presentationLatency). `.dataPlayedBack` fires at
    /// render time, so on high-latency routes (Bluetooth A2DP/HFP: often 0.15–0.25 s) the last samples are heard after
    /// it. The tail is extended to cover that; it is never shortened below `tail`.
    public var outputLatency: TimeInterval = 0

    /// Silence kept after drain: `max(tail, outputLatency + acousticDecay)`.
    public var effectiveTail: TimeInterval {
        let latency = outputLatency.isFinite ? min(max(0, outputLatency), 1.0) : 0
        return max(Self.tail, latency + Self.acousticDecay)
    }
    public private(set) var epoch = 0
    private var pendingBuffers = 0
    private var expectedEnd: Date?
    private var drainedAt: Date?

    public init() {}

    /// A TTS buffer of `duration` seconds was scheduled. Returns the epoch to pass back to `playedBack`.
    @discardableResult
    public mutating func scheduled(duration: TimeInterval, at now: Date) -> Int {
        pendingBuffers += 1
        let start = max(now, expectedEnd ?? now)
        expectedEnd = start.addingTimeInterval(max(0, duration))
        return epoch
    }

    /// The player rendered (or discarded) a buffer from `epoch`. Stale epochs (before a flush) are ignored.
    public mutating func playedBack(epoch bufferEpoch: Int, at now: Date) {
        guard bufferEpoch == epoch, pendingBuffers > 0 else { return }
        pendingBuffers -= 1
        if pendingBuffers == 0 {
            expectedEnd = nil
            drainedAt = now
        }
    }

    /// Playback was stopped (barge-in, session stop, graph teardown): nothing is queued any more.
    public mutating func flushed(at now: Date) {
        let wasPlaying = pendingBuffers > 0
        epoch += 1
        pendingBuffers = 0
        expectedEnd = nil
        if wasPlaying { drainedAt = now }
    }

    /// The user deliberately cut speech off (orb click, Esc, TTS toggled off, voice barge-in): flush and open the mic
    /// at once, without the decay tail, so the first syllable of what they say next is not replaced by silence.
    public mutating func interrupted() {
        epoch += 1
        pendingBuffers = 0
        expectedEnd = nil
        drainedAt = nil
    }

    /// True while TTS is (or was within `tail`) audible, ignoring AEC: drives the "Speaking…" UI status.
    public func isPlaying(at now: Date) -> Bool {
        guard pendingBuffers > 0 else { return false }
        if let expectedEnd, now > expectedEnd.addingTimeInterval(Self.lostCallbackGrace) { return false }
        return true
    }

    /// True when the mic must be silenced to stop the assistant hearing itself.
    public func isGating(at now: Date) -> Bool {
        guard !aecActive else { return false }
        if isPlaying(at: now) { return true }
        if let drainedAt, now.timeIntervalSince(drainedAt) < effectiveTail { return true }
        return false
    }
}
