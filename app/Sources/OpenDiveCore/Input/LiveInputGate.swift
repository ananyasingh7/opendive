// ABOUTME: Pre-flight guard for the live harnesses (--live-selftest, --perf-bench): refuses every further step once a
// ABOUTME: system authentication dialog / login window is frontmost, and stays tripped so the run aborts cleanly.

import Foundation

/// Phase 3 incident: a SecurityAgent dialog appeared mid self-test and synthetic keystrokes most likely went into it.
/// The executor refuses batches on its own; this gate also covers raw harness input (DirectClicker) and turns the rest
/// of the run into an explicit abort instead of a cascade of FAILs.
public final class LiveInputGate: @unchecked Sendable {
    public typealias FrontmostProvider = @Sendable () -> String?

    private let frontmost: FrontmostProvider
    private let lock = NSLock()
    private var reason: String?
    private var checks = 0

    public init(frontmost: @escaping FrontmostProvider) {
        self.frontmost = frontmost
    }

    /// True when `step` may post input. The first refusal records why and latches: every later call returns false.
    @discardableResult
    public func clear(_ step: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        checks += 1
        guard reason == nil else { return false }
        let bundle = frontmost()
        guard InputPolicy.isProtectedFrontmost(bundleId: bundle) else { return true }
        reason = "ABORTED before \(step): a system authentication dialog is frontmost (\(bundle ?? "?")); no further input will be "
            + "posted. Dismiss it and rerun."
        return false
    }

    public var isTripped: Bool { lock.withLock { reason != nil } }
    public var abortReason: String? { lock.withLock { reason } }
    public var checkCount: Int { lock.withLock { checks } }

    /// New harness run.
    public func reset() {
        lock.withLock {
            reason = nil
            checks = 0
        }
    }
}
