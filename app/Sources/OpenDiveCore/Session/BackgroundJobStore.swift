// ABOUTME: Pure state for background Hermes jobs (v1.4 `job.update`), gateway health (`hermes.status`) and the 8 s
// ABOUTME: post-stop lockout. Kept apart from foreground screen state so a running job never blocks or snaps the orb.

import Foundation

/// One background job as the drawer shows it.
public struct BackgroundJob: Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var status: JobStatus
    public var detail: String?
    /// 0…100, nil = indeterminate.
    public var progressPct: Double?
    public var summary: String?
    public var artifactPaths: [String]
    public var canSteer: Bool
    public var canCancel: Bool
    public var source: JobSource?
    public var error: String?
    public var originTurnId: String?
    /// The user pressed Cancel; the job stays listed as running until its terminal `job.update` arrives.
    public var cancelRequested = false
    /// Last instruction sent with `job.steer` (shown under the title until the daemon reports progress).
    public var lastSteer: String?
    public var startedAt: Date
    public var updatedAt: Date
    /// Daemon timestamp of the last applied update (out-of-order guard).
    public var lastTsMs: Int64?

    public var isActive: Bool { !status.isTerminal }
    /// Steer / cancel controls are offered only while the job can still take them.
    public var steerable: Bool { isActive && canSteer && !cancelRequested }
    public var cancellable: Bool { isActive && canCancel && !cancelRequested }
    /// 0…1 for progress bars, nil when indeterminate.
    public var fraction: Double? { progressPct.map { min(max($0, 0), 100) / 100 } }
}

/// What a `job.update` did, so the coordinator can play a completion notice exactly once.
public enum JobTransition: Equatable, Sendable {
    case started
    case updated
    case finished(JobStatus)
    /// Stale (older `ts_ms`) or a late non-terminal update for a finished job: nothing changed.
    case ignored
}

/// `hermes.status` as the orb and Settings show it.
public struct HermesHealthState: Equatable, Sendable {
    /// nil until the daemon first reports (an old daemon never does: no notice is shown then).
    public var available: Bool?
    public var url: String?
    public var model: String?
    public var mcpActive: Bool?
    public var rateLimited: Bool
    public var detail: String?

    public init(available: Bool? = nil, url: String? = nil, model: String? = nil, mcpActive: Bool? = nil,
                rateLimited: Bool = false, detail: String? = nil) {
        self.available = available
        self.url = url
        self.model = model
        self.mcpActive = mcpActive
        self.rateLimited = rateLimited
        self.detail = detail
    }
}

public struct BackgroundJobStore: Equatable, Sendable {
    /// Finished jobs kept for the drawer (newest first) before the oldest drop off.
    public static let recentLimit = 8
    /// Length of the daemon's post-stop lockout, used when the app applies it optimistically on a physical takeover.
    public static let lockoutMs: Int64 = 8_000

    public private(set) var jobs: [BackgroundJob] = []
    public private(set) var hermes = HermesHealthState()
    /// Epoch ms; nil = no lockout.
    public private(set) var lockoutUntilMs: Int64?

    public init() {}

    // MARK: Jobs

    @discardableResult
    public mutating func apply(_ update: JobUpdatePayload, at now: Date = Date()) -> JobTransition {
        guard let status = update.statusValue else { return .ignored } // unknown future status: keep what we have
        if let index = jobs.firstIndex(where: { $0.id == update.jobId }) {
            var job = jobs[index]
            if let ts = update.tsMs, let last = job.lastTsMs, ts < last { return .ignored }
            // A finished job never comes back to life from a late progress event.
            if job.status.isTerminal, !status.isTerminal { return .ignored }
            let wasActive = job.isActive
            merge(update, status: status, into: &job, at: now)
            jobs[index] = job
            sortJobs()
            if wasActive, status.isTerminal { trimRecent(); return .finished(status) }
            return .updated
        }
        var job = BackgroundJob(id: update.jobId, title: update.title, status: status, artifactPaths: [],
                                canSteer: update.canSteer, canCancel: update.canCancel, startedAt: now, updatedAt: now)
        merge(update, status: status, into: &job, at: now)
        jobs.append(job)
        sortJobs()
        if status.isTerminal { trimRecent(); return .finished(status) }
        return .started
    }

    private func merge(_ update: JobUpdatePayload, status: JobStatus, into job: inout BackgroundJob, at now: Date) {
        job.title = update.title
        job.status = status
        job.detail = update.detail ?? (status.isTerminal ? nil : job.detail)
        job.progressPct = update.progressPct ?? (status == .completed ? 100 : job.progressPct)
        job.summary = update.summary ?? job.summary
        if !update.artifactPaths.isEmpty { job.artifactPaths = update.artifactPaths }
        job.canSteer = update.canSteer
        job.canCancel = update.canCancel
        job.source = update.sourceValue ?? job.source
        job.error = update.error ?? (status == .failed ? job.error : nil)
        job.originTurnId = update.originTurnId ?? job.originTurnId
        job.updatedAt = now
        job.lastTsMs = update.tsMs ?? job.lastTsMs
    }

    /// Active jobs first (oldest first, stable), then finished ones newest first.
    private mutating func sortJobs() {
        let active = jobs.filter(\.isActive).sorted { $0.startedAt < $1.startedAt }
        let done = jobs.filter { !$0.isActive }.sorted { $0.updatedAt > $1.updatedAt }
        jobs = active + done
    }

    private mutating func trimRecent() {
        let done = jobs.filter { !$0.isActive }
        guard done.count > Self.recentLimit else { return }
        let drop = Set(done.suffix(done.count - Self.recentLimit).map(\.id))
        jobs.removeAll { drop.contains($0.id) }
    }

    /// The user pressed Cancel. Returns false when the job is unknown, finished or not cancellable (nothing to send).
    @discardableResult
    public mutating func markCancelRequested(_ jobId: String) -> Bool {
        guard let index = jobs.firstIndex(where: { $0.id == jobId }), jobs[index].cancellable else { return false }
        jobs[index].cancelRequested = true
        return true
    }

    /// The user sent a steer instruction. Returns false when the job cannot take one (nothing to send).
    @discardableResult
    public mutating func noteSteer(_ jobId: String, instruction: String) -> Bool {
        let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let index = jobs.firstIndex(where: { $0.id == jobId }), jobs[index].steerable else { return false }
        jobs[index].lastSteer = text
        return true
    }

    public mutating func clearCompleted() {
        jobs.removeAll { !$0.isActive }
    }

    public func job(_ id: String) -> BackgroundJob? { jobs.first { $0.id == id } }
    public var active: [BackgroundJob] { jobs.filter(\.isActive) }
    public var recent: [BackgroundJob] { jobs.filter { !$0.isActive } }
    public var activeCount: Int { jobs.lazy.filter(\.isActive).count }

    /// Mean progress of the running jobs that report one (0…1), nil when none do.
    public var aggregateProgress: Double? {
        let fractions = active.compactMap(\.fraction)
        return fractions.isEmpty ? nil : fractions.reduce(0, +) / Double(fractions.count)
    }

    /// One line for the menu bar / drawer header: "2 Hermes jobs running", "Hermes: Compare docks · 45%", or the latest
    /// finished job's result.
    public var latestStatusSummary: String? {
        let running = active
        if running.count > 1 { return "\(running.count) Hermes jobs running" }
        if let job = running.first {
            let pct = job.progressPct.map { " · \(Int($0.rounded()))%" } ?? ""
            return "Hermes: \(job.title)\(pct)"
        }
        guard let last = recent.first else { return nil }
        switch last.status {
        case .completed: return "Done: \(last.summary ?? last.title)"
        case .failed: return "Failed: \(last.title)"
        case .cancelled: return "Cancelled: \(last.title)"
        default: return nil
        }
    }

    // MARK: Gateway + lockout

    public mutating func apply(_ status: HermesStatusPayload) {
        hermes = HermesHealthState(available: status.available, url: status.url ?? hermes.url, model: status.model ?? hermes.model,
                                   mcpActive: status.mcpActive ?? hermes.mcpActive, rateLimited: status.rateLimited ?? false,
                                   detail: status.detail)
    }

    /// `state.changed.lockout_until_ms`. A nil value leaves an optimistic local lockout running to its end.
    public mutating func noteLockout(untilMs: Int64?) {
        guard let untilMs else { return }
        lockoutUntilMs = untilMs
    }

    /// A physical takeover / Esc×2 ended an autonomous run: show the lockout before the daemon confirms it.
    public mutating func beginLocalLockout(nowMs: Int64) {
        lockoutUntilMs = max(lockoutUntilMs ?? 0, nowMs + Self.lockoutMs)
    }

    /// Whole seconds left (rounded up), nil when no lockout is running.
    public func lockoutRemainingS(nowMs: Int64) -> Int? {
        guard let until = lockoutUntilMs, until > nowMs else { return nil }
        return Int((until - nowMs + 999) / 1000)
    }

    public mutating func expireLockout(nowMs: Int64) {
        if let until = lockoutUntilMs, until <= nowMs { lockoutUntilMs = nil }
    }
}

extension Date {
    /// Epoch milliseconds (the IPC `ts_ms` / `lockout_until_ms` unit).
    public var epochMs: Int64 { Int64((timeIntervalSince1970 * 1000).rounded()) }
}
