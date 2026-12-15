// ABOUTME: Pure safety/limits/timing logic of the reactive reflex engine (IPC v1.1 §6.3): validation and hard caps,
// ABOUTME: stale-frame rejection, stability, rate limiting, stop conditions, ≤4 Hz event throttle and end statistics.

import CoreGraphics
import Foundation

public enum ReactiveRejection: Error, Equatable, Sendable {
    case blockedGuideMode
    case invalid(String)

    public var reason: ReactiveEndReason {
        switch self {
        case .blockedGuideMode: return .blockedGuideMode
        case .invalid: return .error
        }
    }

    public var message: String? {
        switch self {
        case .blockedGuideMode: return "Guide mode: input execution is locked"
        case .invalid(let m): return m
        }
    }
}

/// Validated, clamped run limits. All durations in nanoseconds.
public struct ReactiveLimits: Equatable, Sendable {
    public static let maxActionsCap = 300
    public static let timeoutCapMs = 60_000

    public let maxActions: Int
    public let stopCount: Int?
    public let timeoutNs: UInt64
    public let minIntervalNs: UInt64
    public let stableFrames: Int
    public let absentTimeoutNs: UInt64?
    public let roi: NormalizedROI

    public static func validate(_ start: ReactiveStartPayload, mode: SessionMode) -> Result<ReactiveLimits, ReactiveRejection> {
        guard mode == .act else { return .failure(.blockedGuideMode) }
        switch start.action.tool {
        case .mouseClick: break
        case .keyPress:
            guard let keys = start.action.keys, !keys.isEmpty else { return .failure(.invalid("key_press action needs keys")) }
        default: return .failure(.invalid("reactive action must be mouse_click or key_press"))
        }
        let signature = start.signature ?? ReactiveSignature()
        switch start.mode {
        case .colorBlob:
            guard let rgb = signature.rgb, rgb.count == 3 else { return .failure(.invalid("color_blob needs signature.rgb [r,g,b]")) }
        case .templateMatch:
            guard NormalizedROI(signature.templateRoi) != nil else { return .failure(.invalid("template_match needs signature.template_roi")) }
        case .textMatch:
            guard let text = signature.text, !text.trimmingCharacters(in: .whitespaces).isEmpty else {
                return .failure(.invalid("text_match needs signature.text"))
            }
        case .axAppear:
            guard signature.axRole != nil || signature.axLabel != nil else { return .failure(.invalid("ax_appear needs ax_role or ax_label")) }
        case .diffCentroid:
            break
        }
        let roi = start.roi.map { NormalizedROI($0) } ?? NormalizedROI([0, 0, 1000, 1000])
        guard let roi else { return .failure(.invalid("roi must be [x1,y1,x2,y2] in 0..1000")) }

        let maxActions = min(max(start.maxActions ?? 50, 1), maxActionsCap)
        let timeoutMs = min(max(start.timeoutMs ?? 15_000, 100), timeoutCapMs)
        let cooldownMs = max(start.cooldownMs ?? 30, 0)
        let cpm = min(max(start.maxCpm ?? 600, 1), 6000)
        let intervalMs = max(Double(cooldownMs), 60_000 / Double(cpm))
        return .success(ReactiveLimits(
            maxActions: maxActions,
            stopCount: start.stopOn?.count.map { min(max($0, 1), maxActions) },
            timeoutNs: UInt64(timeoutMs) * 1_000_000,
            minIntervalNs: UInt64(intervalMs * 1e6),
            stableFrames: min(max(start.stableFrames ?? 1, 1), 10),
            absentTimeoutNs: start.stopOn?.signatureAbsentMs.map { UInt64(max($0, 50)) * 1_000_000 },
            roi: roi))
    }
}

/// Rejects detections a frame could not yet have updated after our own action (compositor lag; live bench: 17 of
/// 40 rapid-target frames still showed the previous target at its old spot).
///
/// - Pointer actions: a match within `samePointRadius` of the spot we just clicked is stale until the evidence is
///   `window` past the action. Matches elsewhere are new content and are accepted at once.
/// - Key actions (no point): any match is stale inside the window.
/// "Evidence time" is the frame's display time, or the evaluation time when re-checking an unchanged screen (SCStream
/// delivers nothing while static, so a persistent target is re-examined once the window has passed).
public struct StaleFrameFilter: Sendable {
    public let frameIntervalNs: UInt64
    public let windowNs: UInt64
    public let samePointRadius: CGFloat
    public private(set) var lastActionNs: UInt64?
    public private(set) var lastActionPoint: CGPoint?

    /// Wall-clock floor for the same-spot window: it covers the target app's reaction to our click, which does not get
    /// faster with the capture rate. 100 ms = the tuned 6 frames at 60 fps; at 120 fps 6 frames (50 ms) re-clicked a
    /// target still fading out 60 ms after the click (live arena, final verification).
    public static let minimumWindowNs: UInt64 = 100_000_000

    public init(frameInterval: TimeInterval = 1.0 / 60, windowIntervals: UInt64 = 6, samePointRadius: CGFloat = 6) {
        frameIntervalNs = UInt64(frameInterval * 1e9)
        windowNs = max(frameIntervalNs * windowIntervals, Self.minimumWindowNs)
        self.samePointRadius = samePointRadius
    }

    public mutating func noteAction(atNs: UInt64, point: CGPoint?) {
        lastActionNs = atNs
        lastActionPoint = point
    }

    public func isStale(evidenceNs: UInt64, detection: CGPoint) -> Bool {
        guard let action = lastActionNs, evidenceNs <= action + windowNs else { return false }
        guard let last = lastActionPoint else { return true }
        return hypot(detection.x - last.x, detection.y - last.y) <= samePointRadius
    }

    /// True once a frame displayed at `frameDisplayNs` can show the result of the last action (one frame interval).
    public func reflectsLastAction(frameDisplayNs: UInt64) -> Bool {
        guard let action = lastActionNs else { return true }
        return frameDisplayNs > action + frameIntervalNs
    }

    /// When an unchanged screen should be re-examined (nil when there is nothing to re-check).
    public var recheckAtNs: UInt64? { lastActionNs.map { $0 + windowNs + 1 } }
}

/// N consecutive fresh frames with the detection in (about) the same place.
public struct StabilityGate: Sendable {
    public let required: Int
    public let radius: CGFloat
    private var streak = 0
    private var last: CGPoint?

    public init(required: Int, radius: CGFloat = 8) {
        self.required = max(1, required)
        self.radius = radius
    }

    public mutating func observe(_ point: CGPoint?) -> Bool {
        guard let point else {
            streak = 0
            last = nil
            return false
        }
        if let last, hypot(point.x - last.x, point.y - last.y) <= radius { streak += 1 } else { streak = 1 }
        last = point
        return streak >= required
    }

    public mutating func reset() {
        streak = 0
        last = nil
    }
}

/// Run bookkeeping: rate limits, stop conditions, throttled events and the final statistics.
public struct ReactiveRun: Sendable {
    public let reactiveId: String
    public let limits: ReactiveLimits
    public let startedNs: UInt64
    public private(set) var actions = 0
    public private(set) var misses = 0
    public private(set) var staleRejected = 0
    public private(set) var reactionsMs: [Double] = []
    public private(set) var lastActionNs: UInt64?
    public private(set) var lastSeenNs: UInt64
    private var lastEventNs: UInt64?
    private var lastEventActions = 0

    public static let eventIntervalNs: UInt64 = 250_000_000 // ≤4 Hz

    public init(reactiveId: String, limits: ReactiveLimits, startedNs: UInt64) {
        self.reactiveId = reactiveId
        self.limits = limits
        self.startedNs = startedNs
        lastSeenNs = startedNs
    }

    public func canAct(nowNs: UInt64) -> Bool {
        guard let last = lastActionNs else { return true }
        return nowNs >= last + limits.minIntervalNs
    }

    public mutating func noteSeen(nowNs: UInt64) { lastSeenNs = max(lastSeenNs, nowNs) }
    public mutating func noteStale() { staleRejected += 1 }
    public mutating func noteMiss() { misses += 1 }

    /// `reactionMs`: display time of the frame that first showed the target → our input posted.
    public mutating func noteAction(atNs: UInt64, reactionMs: Double?) {
        actions += 1
        lastActionNs = atNs
        if let reactionMs { reactionsMs.append(reactionMs) }
    }

    public func stopReason(nowNs: UInt64) -> ReactiveEndReason? {
        if let count = limits.stopCount, actions >= count { return .countReached }
        if actions >= limits.maxActions { return .done }
        if nowNs >= startedNs + limits.timeoutNs { return .timeout }
        if let absent = limits.absentTimeoutNs, nowNs >= lastSeenNs + absent { return .absentTimeout }
        return nil
    }

    /// Returns an event when actions changed and ≥250 ms passed since the previous one.
    public mutating func eventIfDue(nowNs: UInt64) -> ReactiveEventPayload? {
        guard actions != lastEventActions else { return nil }
        if let last = lastEventNs, nowNs < last + Self.eventIntervalNs { return nil }
        lastEventNs = nowNs
        lastEventActions = actions
        return ReactiveEventPayload(reactiveId: reactiveId, actions: actions, lastReactionMs: reactionsMs.last, staleRejected: staleRejected)
    }

    public func ended(reason: ReactiveEndReason, nowNs: UInt64, error: String? = nil) -> ReactiveEndedPayload {
        let elapsedMs = Double(nowNs &- startedNs) / 1e6
        let stats = reactionsMs.isEmpty ? nil : PerfStats(reactionsMs)
        return ReactiveEndedPayload(
            reactiveId: reactiveId, reason: reason, actions: actions, misses: misses, staleRejected: staleRejected,
            elapsedMs: elapsedMs, clicksPerMin: elapsedMs > 0 ? Double(actions) / elapsedMs * 60_000 : 0,
            reactionMeanMs: stats?.mean, reactionP50Ms: stats?.p50, reactionP95Ms: stats?.p95, error: error)
    }
}
