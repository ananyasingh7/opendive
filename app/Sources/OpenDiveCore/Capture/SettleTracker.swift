// ABOUTME: Change-triggered post-action settle (IPC v1.1 `post_action_push`): decides when to push the post-action
// ABOUTME: frame from compositor display times after the batch's last input, capped at `settle_ms_max`.

import Foundation

/// Pure state machine over monotonic nanoseconds (`mach_absolute_time` timebase, as `SCStreamFrameInfo.displayTime`).
///
/// - No fresh frame within `quietWindow` of the last input → the screen did not react: push now (`settled`, unchanged).
/// - Fresh frames → keep absorbing them while they arrive within `quietWindow` of each other (animations), then push.
/// - Never later than `lastInput + cap` (`settled: false` if still changing).
///
/// `quietWindow` defaults to two frame intervals: one for the app to render after the input and one for the
/// compositor/stream to deliver it ("quiet for one frame interval" measured from when the input could first show).
public struct SettleTracker: Sendable {
    public enum Decision: Equatable, Sendable {
        case wait(untilNs: UInt64)
        case push(settled: Bool, changed: Bool)
    }

    public let lastInputNs: UInt64
    public let capNs: UInt64
    public let quietWindowNs: UInt64
    public private(set) var lastChangeNs: UInt64?
    public private(set) var changedFrames = 0

    public init(lastInputNs: UInt64, cap: TimeInterval, frameInterval: TimeInterval = 1.0 / 60, quietIntervals: Double = 2) {
        self.lastInputNs = lastInputNs
        capNs = UInt64(max(0, cap) * 1e9)
        quietWindowNs = UInt64(max(0.001, frameInterval * quietIntervals) * 1e9)
    }

    public var deadlineNs: UInt64 { lastInputNs + capNs }

    /// Feed every delivered frame's display time; frames shown at or before the last input are not evidence.
    public mutating func observe(frameDisplayNs: UInt64) {
        guard frameDisplayNs > lastInputNs else { return }
        changedFrames += 1
        lastChangeNs = max(lastChangeNs ?? 0, frameDisplayNs)
    }

    public func decision(nowNs: UInt64) -> Decision {
        let reference = lastChangeNs ?? lastInputNs
        let quietAt = reference + quietWindowNs
        if nowNs >= quietAt { return .push(settled: true, changed: changedFrames > 0) }
        if nowNs >= deadlineNs { return .push(settled: false, changed: changedFrames > 0) }
        return .wait(untilNs: min(quietAt, deadlineNs))
    }

    public func settleMs(atNs nowNs: UInt64) -> Double { Double(nowNs &- lastInputNs) / 1e6 }
}

/// Ordering of the `post_action_push` reply (§6.2): `action.result` always goes first, the moment the last input
/// lands; a settled frame follows only for `capture_after` batches that completed (not aborted/blocked/errored).
public enum PostActionPush {
    public enum Step: Equatable, Sendable {
        case sendResult
        case settle(cap: TimeInterval)
        case pushFrame(observationId: String?, includeAx: Bool)
    }

    public static func plan(status: ActionStatus, captureAfter: CaptureAfterSpec?) -> [Step] {
        guard let captureAfter, status == .ok else { return [.sendResult] }
        return [.sendResult, .settle(cap: captureAfter.settleCap),
                .pushFrame(observationId: captureAfter.observationId, includeAx: captureAfter.includeAx ?? true)]
    }
}
