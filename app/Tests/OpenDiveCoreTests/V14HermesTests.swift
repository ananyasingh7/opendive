// ABOUTME: Batch 1 (IPC v1.4) tests: hermes_bridge codecs + v1.0–v1.3 compatibility, BackgroundJobStore lifecycle,
// ABOUTME: PresenceGatePolicy (listening window, lock, calls, PTT), ControlPermissionCopy, orb accents / sticky position.

import CoreGraphics
import Foundation
import XCTest
@testable import OpenDiveCore

private let uuid = "6f1c2b8a-3d4e-4f5a-8b6c-7d8e9f0a1b2c"
private let display = DisplayDescriptor(id: 1, name: "Studio Display", width: 2560, height: 1440, scale: 2)

private func object(_ data: Data) throws -> [String: Any] {
    try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private func envelope(_ type: String, _ payload: String) -> String {
    #"{"type":"\#(type)","id":"\#(uuid)","ts":1797280000000,"payload":\#(payload)}"#
}

// MARK: - IPC v1.4 codecs

final class V14ProtocolTests: XCTestCase {
    func testMessageTypesAndCapabilitiesMatchTheContract() {
        XCTAssertEqual(MessageType.jobUpdate, "job.update")
        XCTAssertEqual(MessageType.jobCancel, "job.cancel")
        XCTAssertEqual(MessageType.jobSteer, "job.steer")
        XCTAssertEqual(MessageType.hermesStatus, "hermes.status")
        XCTAssertEqual(MessageType.presenceUpdate, "presence.update")
        XCTAssertEqual(Capability.v14, ["hermes_bridge", "mcp_broker"])
        XCTAssertEqual(Capability.all, Capability.core + ["hermes_bridge", "mcp_broker"])
        XCTAssertEqual(Capability.core, ["post_action_push", "roi_capture", "frame_timing", "reactive_reflex", "turn_outcomes",
                                         "app_introspection", "native_commands"])
        XCTAssertTrue(Capability.hermesBridgeNegotiated(daemon: Capability.all))
        XCTAssertFalse(Capability.hermesBridgeNegotiated(daemon: Capability.core))
        XCTAssertFalse(Capability.hermesBridgeNegotiated(daemon: nil))
    }

    func testDecodesTheContractJobUpdateExample() throws {
        let line = envelope("job.update", #"{"job_id":"job-1","status":"progress","title":"Compare Thunderbolt 5 docks","origin_turn_id":null,"detail":"Checking 140W charging specs","progress_pct":45.0,"summary":null,"artifact_paths":[],"can_steer":true,"can_cancel":true,"source":"opendive","error":null,"ts_ms":1797280000000}"#)
        let p = try EnvelopeCodec.payload(JobUpdatePayload.self, from: line)
        XCTAssertEqual(p.jobId, "job-1")
        XCTAssertEqual(p.statusValue, .progress)
        XCTAssertEqual(p.progressPct, 45)
        XCTAssertEqual(p.sourceValue, .opendive)
        XCTAssertEqual(p.tsMs, 1_797_280_000_000)
        XCTAssertNil(p.summary)
    }

    func testJobUpdateRequiredOnlyAppliesSchemaDefaultsAndToleratesFutureValues() throws {
        let minimal = try EnvelopeCodec.payload(JobUpdatePayload.self, from: envelope("job.update", #"{"job_id":"j","status":"queued","title":"T"}"#))
        XCTAssertEqual(minimal.artifactPaths, [])
        XCTAssertTrue(minimal.canSteer)
        XCTAssertTrue(minimal.canCancel)
        XCTAssertNil(minimal.progressPct)
        XCTAssertNil(minimal.source)
        let future = try EnvelopeCodec.payload(JobUpdatePayload.self, from: envelope("job.update", #"{"job_id":"j","status":"paused_by_gateway","title":"T","source":"hermes_mobile","extra":1}"#))
        XCTAssertNil(future.statusValue, "an unknown status still decodes")
        XCTAssertNil(future.sourceValue)
        XCTAssertThrowsError(try EnvelopeCodec.payload(JobUpdatePayload.self, from: envelope("job.update", #"{"job_id":"j","status":"queued"}"#)),
                             "title is required")
    }

    func testHermesStatusDecodesFullAndRequiredOnly() throws {
        let full = try EnvelopeCodec.payload(HermesStatusPayload.self, from: envelope("hermes.status", #"{"available":true,"url":"http://127.0.0.1:8642","model":"deepseek/deepseek-v4.1-flash-1214","mcp_active":true,"rate_limited":false,"detail":null,"ts_ms":1797280000000}"#))
        XCTAssertEqual(full, HermesStatusPayload(available: true, url: "http://127.0.0.1:8642", model: "deepseek/deepseek-v4.1-flash-1214",
                                                 mcpActive: true, rateLimited: false, detail: nil, tsMs: 1_797_280_000_000))
        let bare = try EnvelopeCodec.payload(HermesStatusPayload.self, from: envelope("hermes.status", #"{"available":false}"#))
        XCTAssertFalse(bare.available)
        XCTAssertNil(bare.mcpActive)
    }

    func testAppToDaemonPayloadsEncodeContractKeysOnly() throws {
        let cancel = try object(JSONEncoder().encode(JobCancelPayload(jobId: "job-1")))
        XCTAssertEqual(cancel as NSDictionary, ["job_id": "job-1", "reason": "user_cancel"])
        let cancelBare = try object(JSONEncoder().encode(JobCancelPayload(jobId: "job-1", reason: nil)))
        XCTAssertEqual(cancelBare as NSDictionary, ["job_id": "job-1"], "nil reason is omitted")
        let steer = try object(JSONEncoder().encode(JobSteerPayload(jobId: "job-1", instruction: "Only under $300")))
        XCTAssertEqual(steer as NSDictionary, ["job_id": "job-1", "instruction": "Only under $300"])
        let presence = try object(JSONEncoder().encode(PresenceUpdatePayload(screenLocked: true, hidIdleS: -3, tsMs: 5)))
        XCTAssertEqual(presence as NSDictionary, ["screen_locked": true, "hid_idle_s": 0, "ts_ms": 5],
                       "only set fields are sent; idle is clamped to ≥ 0")
        XCTAssertEqual(try object(JSONEncoder().encode(PresenceUpdatePayload())) as NSDictionary, [:])
        // Brief / schema names resolve to the same types.
        let message: PresenceUpdateMessage = PresenceUpdatePayload(otherMicActive: true)
        XCTAssertEqual(message.otherMicActive, true)
    }

    func testSessionStartCarriesV14OptionsOnlyToANegotiatedDaemon() throws {
        let options = HermesSessionOptions(hermesEnabled: true, hermesUrl: "http://127.0.0.1:8642", decisionEnabled: false,
                                           decisionModel: "google/gemini-decision-1", ambientGateEnabled: true, listeningWindowS: 120)
        let v14 = try object(JSONEncoder().encode(SessionStartPayload.make(
            mode: .act, speed: .normal, display: display, pttEnabled: false, ttsEnabled: true, daemonCapabilities: Capability.all,
            hermes: options)))
        XCTAssertEqual(v14["capabilities"] as? [String], Capability.all)
        XCTAssertEqual(v14["hermes_enabled"] as? Bool, true)
        XCTAssertEqual(v14["hermes_url"] as? String, "http://127.0.0.1:8642")
        XCTAssertEqual(v14["decision_enabled"] as? Bool, false)
        XCTAssertEqual(v14["decision_model"] as? String, "google/gemini-decision-1")
        XCTAssertEqual(v14["ambient_gate_enabled"] as? Bool, true)
        XCTAssertEqual(v14["listening_window_s"] as? Int, 120)

        // A v1.3 daemon (extra="forbid") gets exactly the v1.3 payload: no v1.4 keys, no v1.4 capabilities.
        let v13 = try object(JSONEncoder().encode(SessionStartPayload.make(
            mode: .act, speed: .normal, display: display, pttEnabled: false, ttsEnabled: true, daemonCapabilities: Capability.core,
            hermes: options)))
        XCTAssertEqual(Set(v13.keys), ["mode", "speed", "display", "ptt_enabled", "tts_enabled", "capabilities"])
        XCTAssertEqual(v13["capabilities"] as? [String], Capability.core)
        let legacy = try object(JSONEncoder().encode(SessionStartPayload.make(
            mode: .guide, speed: .fastest, display: display, pttEnabled: true, ttsEnabled: false, daemonCapabilities: nil, hermes: options)))
        XCTAssertNil(legacy["hermes_enabled"])
    }

    func testHermesOptionDefaultsMatchTheSchema() {
        let d = HermesSessionOptions()
        XCTAssertTrue(d.hermesEnabled)
        XCTAssertEqual(d.hermesUrl, "http://127.0.0.1:8642")
        XCTAssertTrue(d.decisionEnabled)
        XCTAssertEqual(d.decisionModel, "typesafe/jev-1.16")
        XCTAssertTrue(d.ambientGateEnabled)
        XCTAssertEqual(d.listeningWindowS, 45)
        XCTAssertEqual(HermesSessionOptions(listeningWindowS: -5).listeningWindowS, 0)
    }

    func testGatewayURLMustBeLoopback() {
        XCTAssertEqual(HermesSessionOptions.loopbackURL("http://127.0.0.1:8642"), "http://127.0.0.1:8642")
        XCTAssertEqual(HermesSessionOptions.loopbackURL(" http://localhost:9000/api "), "http://localhost:9000/api")
        XCTAssertEqual(HermesSessionOptions.loopbackURL("http://[::1]:8642"), "http://[::1]:8642")
        XCTAssertNil(HermesSessionOptions.loopbackURL("http://192.168.1.5:8642"))
        XCTAssertNil(HermesSessionOptions.loopbackURL("https://hermes.example.com"))
        XCTAssertNil(HermesSessionOptions.loopbackURL("file:///etc/passwd"))
        XCTAssertNil(HermesSessionOptions.loopbackURL(""))
        XCTAssertNil(HermesSessionOptions.loopbackURL(nil))
    }

    func testStateChangedV14FieldsDecodeAndLegacyPayloadsStillDo() throws {
        let v14 = try EnvelopeCodec.payload(StateChangedPayload.self, from: envelope("state.changed", #"{"state":"ACTING","previous":"IDLE","reason":"mcp_goal","message":null,"needs_input":false,"source":"hermes_cron","active_job_id":"job-9","lockout_until_ms":null}"#))
        XCTAssertEqual(v14.state, .acting)
        XCTAssertEqual(v14.sourceValue, .hermesCron)
        XCTAssertEqual(v14.activeJobId, "job-9")
        XCTAssertNil(v14.lockoutUntilMs)
        let lockout = try EnvelopeCodec.payload(StateChangedPayload.self, from: envelope("state.changed", #"{"state":"LISTENING","previous":"ACTING","reason":"user_override","source":null,"lockout_until_ms":1797280008000}"#))
        XCTAssertNil(lockout.sourceValue)
        XCTAssertEqual(lockout.lockoutUntilMs, 1_797_280_008_000)
        // v1.0 shape (no v1.1–v1.4 fields at all).
        let v10 = try EnvelopeCodec.payload(StateChangedPayload.self, from: envelope("state.changed", #"{"state":"LISTENING","previous":"IDLE","reason":"session_started"}"#))
        XCTAssertNil(v10.source)
        XCTAssertNil(v10.message)
        // Encoding a legacy value emits no v1.4 keys.
        let encoded = try object(JSONEncoder().encode(StateChangedPayload(state: .listening, previous: .idle, reason: "x")))
        XCTAssertEqual(Set(encoded.keys), ["state", "previous", "reason"])
    }

    func testTurnOutcomeV14FieldsAndV13Compatibility() throws {
        let v14 = try EnvelopeCodec.payload(TurnOutcomePayload.self, from: envelope("turn.outcome", #"{"turn_id":"\#(uuid)","status":"completed","code":"ok","message":"Hermes is researching docks.","completed":[],"remaining":[],"retryable":false,"actions":0,"elapsed_ms":420,"route":"hermes_background","job_id":"job-1","source":"user"}"#))
        XCTAssertEqual(v14.routeValue, .hermesBackground)
        XCTAssertEqual(v14.jobId, "job-1")
        XCTAssertEqual(v14.sourceValue, .user)
        let v13 = try EnvelopeCodec.payload(TurnOutcomePayload.self, from: envelope("turn.outcome", #"{"turn_id":"\#(uuid)","status":"partial","code":"action_limit","message":"m","completed":[],"remaining":[],"retryable":true,"actions":3,"elapsed_ms":9}"#))
        XCTAssertNil(v13.route)
        XCTAssertNil(v13.routeValue)
        XCTAssertNil(v13.jobId)
        XCTAssertEqual(TurnRoute.allCases.count, 9)
    }

    func testTaskSourceAutonomy() {
        XCTAssertFalse(TaskSource.user.isAutonomous)
        for source in [TaskSource.hermesCli, .hermesWebui, .hermesCron, .mcp] { XCTAssertTrue(source.isAutonomous) }
        XCTAssertTrue(JobStatus.completed.isTerminal && JobStatus.failed.isTerminal && JobStatus.cancelled.isTerminal)
        XCTAssertFalse(JobStatus.needsInput.isTerminal || JobStatus.steering.isTerminal)
    }
}

// MARK: - BackgroundJobStore

final class BackgroundJobStoreTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_797_280_000)

    private func update(_ id: String, _ status: JobStatus, title: String = "Compare docks", pct: Double? = nil,
                        detail: String? = nil, summary: String? = nil, artifacts: [String] = [], ts: Int64? = nil,
                        canSteer: Bool = true, canCancel: Bool = true, error: String? = nil) -> JobUpdatePayload {
        JobUpdatePayload(jobId: id, status: status, title: title, detail: detail, progressPct: pct, summary: summary,
                         artifactPaths: artifacts, canSteer: canSteer, canCancel: canCancel, source: .opendive, error: error, tsMs: ts)
    }

    func testQueuedProgressSteeringCompletedLifecycle() {
        var store = BackgroundJobStore()
        XCTAssertEqual(store.apply(update("j1", .queued), at: t0), .started)
        XCTAssertEqual(store.activeCount, 1)
        XCTAssertEqual(store.apply(update("j1", .running, detail: "Searching"), at: t0 + 1), .updated)
        XCTAssertEqual(store.apply(update("j1", .progress, pct: 45, detail: "Checking 140W specs"), at: t0 + 2), .updated)
        XCTAssertEqual(store.job("j1")?.fraction ?? -1, 0.45, accuracy: 1e-9)
        XCTAssertEqual(store.latestStatusSummary, "Hermes: Compare docks · 45%")

        XCTAssertTrue(store.noteSteer("j1", instruction: "  only under $300  "))
        XCTAssertEqual(store.job("j1")?.lastSteer, "only under $300")
        XCTAssertEqual(store.apply(update("j1", .steering, pct: 50), at: t0 + 3), .updated)
        XCTAssertEqual(store.job("j1")?.status, .steering)

        XCTAssertEqual(store.apply(update("j1", .completed, summary: "3 docks under $300", artifacts: ["/tmp/docks.md"]), at: t0 + 4),
                       .finished(.completed))
        let done = store.job("j1")
        XCTAssertEqual(done?.progressPct, 100, "completion fills the bar")
        XCTAssertEqual(done?.artifactPaths, ["/tmp/docks.md"])
        XCTAssertEqual(done?.summary, "3 docks under $300")
        XCTAssertNil(done?.detail, "the stale progress line is dropped once finished")
        XCTAssertEqual(store.activeCount, 0)
        XCTAssertEqual(store.latestStatusSummary, "Done: 3 docks under $300")
        XCTAssertFalse(store.noteSteer("j1", instruction: "more"), "finished jobs take no steering")
        XCTAssertFalse(store.markCancelRequested("j1"))
    }

    func testCancelIsRequestedThenConfirmedByTheTerminalUpdate() {
        var store = BackgroundJobStore()
        store.apply(update("j1", .running), at: t0)
        XCTAssertTrue(store.markCancelRequested("j1"))
        XCTAssertEqual(store.job("j1")?.cancelRequested, true)
        XCTAssertTrue(store.job("j1")?.isActive == true, "stays running until the daemon confirms")
        XCTAssertFalse(store.job("j1")?.cancellable == true, "no second cancel")
        XCTAssertFalse(store.job("j1")?.steerable == true)
        XCTAssertFalse(store.markCancelRequested("j1"))
        XCTAssertEqual(store.apply(update("j1", .cancelled), at: t0 + 1), .finished(.cancelled))
        XCTAssertEqual(store.latestStatusSummary, "Cancelled: Compare docks")
        XCTAssertFalse(store.markCancelRequested("missing"))
    }

    func testFailureKeepsTheErrorAndTheJob() {
        var store = BackgroundJobStore()
        store.apply(update("j1", .running), at: t0)
        XCTAssertEqual(store.apply(update("j1", .failed, error: "Hermes gateway unreachable"), at: t0 + 1), .finished(.failed))
        XCTAssertEqual(store.job("j1")?.error, "Hermes gateway unreachable")
        XCTAssertEqual(store.latestStatusSummary, "Failed: Compare docks")
    }

    func testStaleAndLateUpdatesNeverResurrectAFinishedJob() {
        var store = BackgroundJobStore()
        store.apply(update("j1", .progress, pct: 60, ts: 2_000), at: t0)
        XCTAssertEqual(store.apply(update("j1", .progress, pct: 30, ts: 1_000), at: t0 + 1), .ignored, "older ts_ms is dropped")
        XCTAssertEqual(store.job("j1")?.progressPct, 60)
        store.apply(update("j1", .completed, ts: 3_000), at: t0 + 2)
        XCTAssertEqual(store.apply(update("j1", .progress, pct: 90, ts: 4_000), at: t0 + 3), .ignored)
        XCTAssertEqual(store.job("j1")?.status, .completed)
        var unknown = update("j1", .running)
        unknown.status = "paused_by_gateway"
        XCTAssertEqual(store.apply(unknown, at: t0 + 4), .ignored)
    }

    func testRespectsCanSteerAndCanCancel() {
        var store = BackgroundJobStore()
        store.apply(update("cron", .running, canSteer: false, canCancel: false), at: t0)
        XCTAssertFalse(store.noteSteer("cron", instruction: "x"))
        XCTAssertFalse(store.markCancelRequested("cron"))
        XCTAssertFalse(store.noteSteer("missing", instruction: "x"))
        store.apply(update("j2", .running), at: t0)
        XCTAssertFalse(store.noteSteer("j2", instruction: "   "), "blank steer is not sent")
    }

    func testConcurrentJobsOrderingAggregateAndClear() {
        var store = BackgroundJobStore()
        store.apply(update("a", .progress, title: "A", pct: 20), at: t0)
        store.apply(update("b", .running, title: "B"), at: t0 + 1)
        store.apply(update("c", .progress, title: "C", pct: 60), at: t0 + 2)
        XCTAssertEqual(store.active.map(\.id), ["a", "b", "c"], "running jobs stay in start order")
        XCTAssertEqual(store.aggregateProgress ?? -1, 0.4, accuracy: 1e-9, "indeterminate jobs do not drag the mean")
        XCTAssertEqual(store.latestStatusSummary, "3 Hermes jobs running")
        store.apply(update("a", .completed, title: "A"), at: t0 + 3)
        store.apply(update("c", .failed, title: "C"), at: t0 + 4)
        XCTAssertEqual(store.jobs.map(\.id), ["b", "c", "a"], "active first, then finished newest first")
        store.clearCompleted()
        XCTAssertEqual(store.jobs.map(\.id), ["b"])
        XCTAssertNil(store.aggregateProgress)
    }

    func testRecentFinishedJobsAreCapped() {
        var store = BackgroundJobStore()
        for i in 0..<(BackgroundJobStore.recentLimit + 4) {
            store.apply(update("j\(i)", .completed, title: "J\(i)"), at: t0 + Double(i))
        }
        XCTAssertEqual(store.recent.count, BackgroundJobStore.recentLimit)
        XCTAssertEqual(store.recent.first?.id, "j\(BackgroundJobStore.recentLimit + 3)", "newest kept")
    }

    func testBackgroundJobsAreIndependentOfForegroundScreenState() {
        // The store has no notion of session state: a foreground screen command (or the session ending) never touches it.
        var store = BackgroundJobStore()
        store.apply(update("j1", .progress, pct: 45), at: t0)
        let before = store
        for state in SessionState.allCases {
            _ = OrbMood.resolve(state: state, speaking: false, reflexActive: false)
            _ = TakeoverArming.resolve(state: state, mode: .act, reflexActive: false, autonomous: false)
        }
        XCTAssertEqual(store, before)
        XCTAssertEqual(store.activeCount, 1)
        // …and job updates never change the foreground mood.
        XCTAssertEqual(OrbMood.resolve(state: .listening, speaking: false, reflexActive: false), .listening)
    }

    func testHermesHealthAndLockoutCountdown() {
        var store = BackgroundJobStore()
        XCTAssertNil(store.hermes.available, "unknown until the daemon reports")
        store.apply(HermesStatusPayload(available: true, url: "http://127.0.0.1:8642", model: "m", mcpActive: true, rateLimited: true))
        XCTAssertEqual(store.hermes.available, true)
        XCTAssertTrue(store.hermes.rateLimited)
        store.apply(HermesStatusPayload(available: false, detail: "connection refused"))
        XCTAssertEqual(store.hermes.available, false)
        XCTAssertEqual(store.hermes.url, "http://127.0.0.1:8642", "fields not resent are kept")
        XCTAssertEqual(store.hermes.mcpActive, true)
        XCTAssertFalse(store.hermes.rateLimited)

        let now: Int64 = 1_797_280_000_000
        store.beginLocalLockout(nowMs: now)
        XCTAssertEqual(store.lockoutRemainingS(nowMs: now), 8)
        XCTAssertEqual(store.lockoutRemainingS(nowMs: now + 7_001), 1)
        store.noteLockout(untilMs: nil)
        XCTAssertEqual(store.lockoutUntilMs, now + 8_000, "a nil daemon value keeps the optimistic lockout")
        store.noteLockout(untilMs: now + 9_000)
        XCTAssertEqual(store.lockoutRemainingS(nowMs: now), 9, "the daemon's value wins")
        store.expireLockout(nowMs: now + 5_000)
        XCTAssertNotNil(store.lockoutUntilMs)
        store.expireLockout(nowMs: now + 9_000)
        XCTAssertNil(store.lockoutUntilMs)
        XCTAssertNil(store.lockoutRemainingS(nowMs: now + 9_000))
    }

    func testEpochMs() {
        XCTAssertEqual(Date(timeIntervalSince1970: 1_797_280_000.5).epochMs, 1_797_280_000_500)
    }
}

// MARK: - PresenceGatePolicy

final class PresenceGatePolicyTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_797_280_000)

    private func closes(_ effects: [PresenceEffect]) -> MicPauseReason? {
        for case .closeMic(let reason) in effects { return reason }
        return nil
    }

    private func reports(_ effects: [PresenceEffect]) -> [PresenceUpdatePayload] {
        effects.compactMap { if case .report(let p) = $0 { return p } else { return nil } }
    }

    func testListeningWindowExpiresAfter45IdleSeconds() {
        var policy = PresenceGatePolicy()
        XCTAssertEqual(policy.sessionStarted(at: t0), [])
        XCTAssertEqual(policy.tick(at: t0 + 44.9), [])
        XCTAssertEqual(policy.secondsRemaining(at: t0 + 40) ?? -1, 5, accuracy: 1e-9)
        let effects = policy.tick(at: t0 + 45)
        XCTAssertEqual(closes(effects), .listeningWindow)
        XCTAssertEqual(reports(effects).first?.listeningWindowExpired, true)
        XCTAssertEqual(policy.pauseReason, .listeningWindow)
        XCTAssertEqual(policy.pauseReason?.caption, "Mic paused · ⌥⇧Space or hold Fn to talk")
        XCTAssertEqual(policy.tick(at: t0 + 90), [], "expires once")
    }

    func testAcceptedCommandResetsTheWindow() {
        var policy = PresenceGatePolicy()
        _ = policy.sessionStarted(at: t0)
        policy.commandAccepted(at: t0 + 40)
        XCTAssertEqual(policy.tick(at: t0 + 60), [])
        XCTAssertEqual(closes(policy.tick(at: t0 + 85)), .listeningWindow)
    }

    func testWindowPausesWhileAForegroundTaskRuns() {
        var policy = PresenceGatePolicy(windowSeconds: 15)
        _ = policy.sessionStarted(at: t0)
        policy.setBusy(true, at: t0 + 10)
        XCTAssertEqual(policy.tick(at: t0 + 100), [], "never expires mid-task")
        XCTAssertNil(policy.secondsRemaining(at: t0 + 100))
        policy.setBusy(false, at: t0 + 100)
        XCTAssertEqual(policy.tick(at: t0 + 114), [], "the window restarts when the task ends")
        XCTAssertEqual(closes(policy.tick(at: t0 + 115)), .listeningWindow)
    }

    func testWakeReopensAndRestartsTheWindow() {
        var policy = PresenceGatePolicy()
        _ = policy.sessionStarted(at: t0)
        _ = policy.tick(at: t0 + 45)
        let wake = policy.wake(at: t0 + 60)
        XCTAssertEqual(wake.first, .reopenMic)
        XCTAssertEqual(reports(wake).first?.listeningWindowExpired, false)
        XCTAssertTrue(policy.micOpen)
        XCTAssertEqual(policy.tick(at: t0 + 104), [])
        XCTAssertEqual(closes(policy.tick(at: t0 + 105)), .listeningWindow)
        XCTAssertEqual(policy.wake(at: t0 + 106).first, .reopenMic)
        XCTAssertEqual(policy.wake(at: t0 + 107), [], "waking an open mic does nothing")
    }

    func testOffSettingAndPTTBypassTheWindow() {
        var off = PresenceGatePolicy(windowSeconds: 0)
        _ = off.sessionStarted(at: t0)
        XCTAssertEqual(off.tick(at: t0 + 10_000), [])
        var ptt = PresenceGatePolicy(windowSeconds: 15, pttEnabled: true)
        _ = ptt.sessionStarted(at: t0)
        XCTAssertEqual(ptt.tick(at: t0 + 10_000), [], "push-to-talk only streams while Fn is held")
        XCTAssertNil(ptt.secondsRemaining(at: t0))
        // Hard gates still apply under PTT.
        XCTAssertEqual(closes(ptt.setScreenLocked(true, at: t0 + 1)), .screenLocked)
        var gateOff = PresenceGatePolicy(ambientGateEnabled: false)
        _ = gateOff.sessionStarted(at: t0)
        XCTAssertEqual(gateOff.tick(at: t0 + 10_000), [])
        XCTAssertNil(closes(gateOff.setOtherMicActive(true, at: t0)), "ambient gate off = classic always-on listening")
    }

    func testScreenLockClosesAndUnlockWaitsForTheUser() {
        var policy = PresenceGatePolicy()
        _ = policy.sessionStarted(at: t0)
        let lock = policy.setScreenLocked(true, at: t0 + 5)
        XCTAssertEqual(closes(lock), .screenLocked)
        XCTAssertEqual(reports(lock).first?.screenLocked, true)
        XCTAssertEqual(policy.setScreenLocked(true, at: t0 + 6), [], "no duplicate events")
        let unlock = policy.setScreenLocked(false, at: t0 + 9)
        XCTAssertFalse(unlock.contains(.reopenMic), "the mic stays paused until the person asks for it")
        XCTAssertEqual(reports(unlock).first?.screenLocked, false)
        XCTAssertEqual(policy.pauseReason, .listeningWindow)
        XCTAssertEqual(policy.wake(at: t0 + 10).first, .reopenMic)
    }

    func testDisplaySleepClosesTheMic() {
        var policy = PresenceGatePolicy()
        _ = policy.sessionStarted(at: t0)
        let sleep = policy.setDisplayAsleep(true, at: t0 + 1)
        XCTAssertEqual(closes(sleep), .displayAsleep)
        XCTAssertEqual(reports(sleep).first?.displayAsleep, true)
        // With the window off, waking the display reopens directly.
        var noWindow = PresenceGatePolicy(windowSeconds: 0)
        _ = noWindow.sessionStarted(at: t0)
        _ = noWindow.setDisplayAsleep(true, at: t0 + 1)
        XCTAssertTrue(noWindow.setDisplayAsleep(false, at: t0 + 2).contains(.reopenMic))
    }

    func testCallMutesAndUnmutesCleanly() {
        var policy = PresenceGatePolicy()
        _ = policy.sessionStarted(at: t0)
        let call = policy.setOtherMicActive(true, at: t0 + 10)
        XCTAssertEqual(closes(call), .otherMicActive)
        XCTAssertEqual(reports(call).first?.otherMicActive, true)
        XCTAssertEqual(policy.pauseReason?.caption, "On a call — mic paused")
        XCTAssertEqual(policy.tick(at: t0 + 600), [PresenceEffect.report(PresenceUpdatePayload(listeningWindowExpired: true, tsMs: (t0 + 600).epochMs))],
                       "the window still expires underneath but the mic is already closed")
        let ended = policy.setOtherMicActive(false, at: t0 + 700)
        XCTAssertFalse(ended.contains(.reopenMic), "an expired window keeps it paused after the call")
        // A short call inside the window unmutes on its own with a fresh window.
        var short = PresenceGatePolicy()
        _ = short.sessionStarted(at: t0)
        _ = short.setOtherMicActive(true, at: t0 + 10)
        XCTAssertEqual(short.setOtherMicActive(false, at: t0 + 30).first, .reopenMic)
        XCTAssertEqual(short.tick(at: t0 + 74), [])
        XCTAssertEqual(closes(short.tick(at: t0 + 75)), .listeningWindow)
    }

    func testCallAlreadyActiveAtSessionStartKeepsTheMicClosed() {
        var policy = PresenceGatePolicy()
        _ = policy.setOtherMicActive(true, at: t0)
        XCTAssertEqual(policy.sessionStarted(at: t0 + 1), [.closeMic(.otherMicActive)])
        policy.sessionEnded()
        XCTAssertNil(policy.pauseReason, "no session, nothing paused")
    }

    func testWindowOptionsSnap() {
        XCTAssertEqual(PresenceGatePolicy.windowOptions, [15, 45, 120, 0])
        XCTAssertEqual(PresenceGatePolicy.snapWindow(0), 0)
        XCTAssertEqual(PresenceGatePolicy.snapWindow(-1), 0)
        XCTAssertEqual(PresenceGatePolicy.snapWindow(20), 15)
        XCTAssertEqual(PresenceGatePolicy.snapWindow(45), 45)
        XCTAssertEqual(PresenceGatePolicy.snapWindow(100), 120)
        XCTAssertEqual(PresenceGatePolicy.snapWindow(600), 120)
    }

    func testCaptionTrackerShowsThePausedMic() {
        var tracker = VoiceCaptionTracker()
        tracker.micPaused = MicPauseReason.listeningWindow.caption
        XCTAssertEqual(tracker.caption(at: t0, state: .listening), .micPaused("Mic paused · ⌥⇧Space or hold Fn to talk"))
        XCTAssertEqual(tracker.caption(at: t0, state: .idle), .hidden)
        tracker.micPaused = nil
        XCTAssertNotEqual(tracker.caption(at: t0, state: .listening), .micPaused("Mic paused · ⌥⇧Space or hold Fn to talk"))
    }
}

// MARK: - ControlPermissionCopy

final class ControlPermissionCopyTests: XCTestCase {
    func testMacOS27_2KeepsAccessibilityOnly() {
        let copy = ControlPermissionCopy(os: OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 9))
        XCTAssertFalse(copy.needsProtectionOverride)
        XCTAssertEqual(copy.title, "Accessibility")
        XCTAssertFalse(copy.detail.contains("Protection Override"))
        XCTAssertEqual(copy.settingsPath, "System Settings › Privacy & Security › Accessibility")
        XCTAssertEqual(copy.missingHint, "Allow OpenDive in Accessibility")
    }

    func testMacOS27_3AddsSystemAndAppProtectionOverride() {
        for os in [OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0),
                   OperatingSystemVersion(majorVersion: 27, minorVersion: 4, patchVersion: 1),
                   OperatingSystemVersion(majorVersion: 28, minorVersion: 0, patchVersion: 0)] {
            let copy = ControlPermissionCopy(os: os)
            XCTAssertTrue(copy.needsProtectionOverride, "\(os)")
            XCTAssertEqual(copy.title, "Accessibility + System & App Protection Override")
            XCTAssertTrue(copy.detail.contains("System & App Protection Override"))
            XCTAssertTrue(copy.settingsPath.hasPrefix("System Settings › Privacy & Security › Accessibility"))
            XCTAssertTrue(copy.settingsPath.hasSuffix("System & App Protection Override"))
            XCTAssertEqual(copy.missingHint, "Allow OpenDive in Accessibility and System & App Protection Override")
        }
        XCTAssertFalse(ControlPermissionCopy(os: OperatingSystemVersion(majorVersion: 26, minorVersion: 9, patchVersion: 0)).needsProtectionOverride)
    }
}

// MARK: - Orb: accents, autonomous wake, takeover arming, sticky position

final class OrbHermesBehaviorTests: XCTestCase {
    private let main = OrbScreen(key: "MAIN", frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
                                 visibleFrame: CGRect(x: 0, y: 70, width: 1920, height: 985))

    func testSourceBadgeLabels() {
        XCTAssertEqual(OrbSourceBadge.label(for: .hermesCli), "Hermes Task")
        XCTAssertEqual(OrbSourceBadge.label(for: .hermesWebui), "Hermes Task")
        XCTAssertEqual(OrbSourceBadge.label(for: .mcp), "Hermes Task")
        XCTAssertEqual(OrbSourceBadge.label(for: .hermesCron), "Hermes Cron · Autonomous")
        XCTAssertNil(OrbSourceBadge.label(for: .user))
        XCTAssertNil(OrbSourceBadge.label(for: nil))
    }

    func testAccentChipsForOfflineRateLimitedCallAndLockout() {
        let offline = OrbAccents.resolve(autonomousSource: nil, hermesEnabled: true, hermes: HermesHealthState(available: false),
                                         lockoutRemainingS: nil, micPause: nil, activeJobs: 0, jobProgress: nil)
        XCTAssertEqual(offline.chips, [.init(text: "Hermes offline · Screen control active", tone: .amber)])
        let busy = OrbAccents.resolve(autonomousSource: .hermesCron, hermesEnabled: true,
                                      hermes: HermesHealthState(available: true, rateLimited: true), lockoutRemainingS: nil,
                                      micPause: .otherMicActive, activeJobs: 2, jobProgress: 0.5)
        XCTAssertEqual(busy.sourceBadge, "Hermes Cron · Autonomous")
        XCTAssertEqual(busy.chips.map(\.text), ["On a call — mic paused", "OpenRouter busy · Clicks prioritized"])
        XCTAssertEqual(busy.activeJobs, 2)
        let disabled = OrbAccents.resolve(autonomousSource: nil, hermesEnabled: false, hermes: HermesHealthState(available: false),
                                          lockoutRemainingS: nil, micPause: nil, activeJobs: 0, jobProgress: nil)
        XCTAssertTrue(disabled.isEmpty, "no Hermes notices when Hermes is off or the daemon never reported")
        XCTAssertTrue(OrbAccents.resolve(autonomousSource: nil, hermesEnabled: true, hermes: HermesHealthState(), lockoutRemainingS: nil,
                                         micPause: nil, activeJobs: 0, jobProgress: nil).isEmpty)
        let lockout = OrbAccents.resolve(autonomousSource: .mcp, hermesEnabled: true, hermes: HermesHealthState(available: true),
                                         lockoutRemainingS: 6, micPause: nil, activeJobs: 0, jobProgress: nil)
        XCTAssertEqual(lockout.chips.first, .init(text: "Taken over — returned to you", tone: .red))
        XCTAssertNil(lockout.sourceBadge, "after a takeover the run is no longer shown as active")
    }

    func testAutonomousWakeOnlyFromIdleAndNeverForTheUser() {
        XCTAssertTrue(AutonomousRunPolicy.wakesFromIdle(localState: .idle, incoming: .acting, source: .mcp))
        XCTAssertTrue(AutonomousRunPolicy.wakesFromIdle(localState: .idle, incoming: .thinking, source: .hermesCron))
        XCTAssertFalse(AutonomousRunPolicy.wakesFromIdle(localState: .listening, incoming: .acting, source: .mcp), "already awake")
        XCTAssertFalse(AutonomousRunPolicy.wakesFromIdle(localState: .idle, incoming: .acting, source: .user))
        XCTAssertFalse(AutonomousRunPolicy.wakesFromIdle(localState: .idle, incoming: .acting, source: nil), "legacy daemon")
        XCTAssertFalse(AutonomousRunPolicy.wakesFromIdle(localState: .idle, incoming: .idle, source: .mcp))
        XCTAssertTrue(AutonomousRunPolicy.isRunning(state: .acting, source: .hermesCli))
        XCTAssertFalse(AutonomousRunPolicy.isRunning(state: .listening, source: .hermesCli))
        XCTAssertFalse(AutonomousRunPolicy.isRunning(state: .acting, source: .user))
        XCTAssertTrue(AutonomousRunPolicy.orbVisible(sessionActive: false, showWhenIdle: false, autonomousActive: true),
                      "an autonomous run shows the orb even with the standby orb hidden")
        XCTAssertFalse(AutonomousRunPolicy.orbVisible(sessionActive: false, showWhenIdle: false, autonomousActive: false))
    }

    func testHumanOverrideIsFullyArmedDuringAutonomousRuns() {
        for state in [SessionState.thinking, .acting, .guiding] {
            for mode in SessionMode.allCases {
                XCTAssertEqual(TakeoverArming.resolve(state: state, mode: mode, reflexActive: false, autonomous: true),
                               TakeoverArming(mouse: true, keyboard: true, kill: true), "\(state) \(mode)")
            }
        }
        // User-initiated turns keep the v0.0.2 rules: mouse only while ACTING in Act mode, never keyboard.
        XCTAssertEqual(TakeoverArming.resolve(state: .thinking, mode: .act, reflexActive: false, autonomous: false),
                       TakeoverArming(mouse: false, keyboard: false, kill: true))
        XCTAssertEqual(TakeoverArming.resolve(state: .acting, mode: .act, reflexActive: false, autonomous: false),
                       TakeoverArming(mouse: true, keyboard: false, kill: true))
        XCTAssertEqual(TakeoverArming.resolve(state: .acting, mode: .guide, reflexActive: false, autonomous: false),
                       TakeoverArming(mouse: false, keyboard: false, kill: true))
        XCTAssertEqual(TakeoverArming.resolve(state: .idle, mode: .act, reflexActive: false, autonomous: false),
                       TakeoverArming(mouse: false, keyboard: false, kill: false))
    }

    func testKeyboardTypingTakesOverOnlyWhenArmed() {
        let detector = TakeoverDetector()
        let key = ObservedInputEvent(kind: .keyDown(keyCode: 0, isAutorepeat: false), location: .zero, userData: 0, timestamp: 1)
        XCTAssertEqual(detector.process(key), .none)
        detector.keyboardTakeoverArmed = true
        detector.killArmed = true
        XCTAssertEqual(detector.process(key), .takeover(.mouseClick))
        var repeatKey = key
        repeatKey.kind = .keyDown(keyCode: 0, isAutorepeat: true)
        XCTAssertEqual(detector.process(repeatKey), .none, "auto-repeat is not a new keystroke")
        var synthetic = key
        synthetic.userData = SyntheticEventTag.magic
        XCTAssertEqual(detector.process(synthetic), .none, "OpenDive's own typing never takes over")
        var ownUI = key
        ownUI.insideOwnUI = true
        XCTAssertEqual(detector.process(ownUI), .none, "typing into OpenDive's own controls is talking to OpenDive")
        // Esc is never a keyboard takeover: Esc × 2 stays the kill.
        let esc1 = ObservedInputEvent(kind: .keyDown(keyCode: 53, isAutorepeat: false), location: .zero, userData: 0, timestamp: 2)
        let esc2 = ObservedInputEvent(kind: .keyDown(keyCode: 53, isAutorepeat: false), location: .zero, userData: 0, timestamp: 2.2)
        XCTAssertEqual(detector.process(esc1), .none)
        XCTAssertEqual(detector.process(esc2), .emergencyKill)
    }

    func testOrbPositionStaysStickyThroughJobUpdatesAndAutonomousWake() {
        // The user drags the orb to a corner.
        var book = OrbAnchorBook()
        let dragged = CGPoint(x: 1700, y: 900)
        book.record(center: dragged, screens: [main])
        let before = book

        // A burst of background job updates, gateway notices and an autonomous MCP wake: the only things these feed are
        // accents (no geometry) and the wake decision (no position).
        var jobs = BackgroundJobStore()
        var accents: [OrbAccents] = []
        for (i, status) in [JobStatus.queued, .running, .progress, .steering, .completed].enumerated() {
            jobs.apply(JobUpdatePayload(jobId: "j", status: status, title: "Docks", progressPct: Double(i) * 25))
            accents.append(OrbAccents.resolve(autonomousSource: .hermesCron, hermesEnabled: true,
                                              hermes: HermesHealthState(available: i % 2 == 0, rateLimited: i == 3),
                                              lockoutRemainingS: i == 4 ? 8 : nil, micPause: nil, activeJobs: jobs.activeCount,
                                              jobProgress: jobs.aggregateProgress))
        }
        XCTAssertTrue(AutonomousRunPolicy.wakesFromIdle(localState: .idle, incoming: .acting, source: .mcp))
        XCTAssertEqual(book, before, "nothing but a drag writes the anchor book")
        XCTAssertEqual(OrbGeometry.resolveCenter(book: book, screens: [main], defaultScreen: main), dragged)
        XCTAssertNil(OrbGeometry.relocationIfOffScreen(center: dragged, book: book, screens: [main], defaultScreen: main))

        // Whatever the accent row's size, the orb frame is a pure function of the dragged center.
        for (i, _) in accents.enumerated() {
            let caption = CGSize(width: 180 + CGFloat(i) * 60, height: 30 + CGFloat(i % 2) * 30)
            let layout = OrbGeometry.layout(center: dragged, caption: caption, popover: i == 2 ? CGSize(width: 332, height: 420) : nil,
                                            screens: [main])
            XCTAssertEqual(layout.orbFrame, OrbGeometry.orbFrame(center: dragged))
            if let frame = layout.captionFrame { XCTAssertFalse(frame.intersects(OrbGeometry.orbFrame(center: dragged).insetBy(dx: 18, dy: 18))) }
        }
    }
}

// MARK: - Real daemon strict validation (skipped without uv or a v1.4 daemon)

final class V14WireDaemonTests: XCTestCase {
    private static let daemonDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("daemon")

    private static let script = #"""
import json, sys
from opendive_daemon import protocol as P
if not hasattr(P, "PresenceUpdate"):
    print(json.dumps({"v14": False})); sys.exit(0)
validated = []
for line in sys.stdin.read().splitlines():
    if not line.strip():
        continue
    try:
        kind, payload = P.parse(line)
        validated.append({"ok": True, "type": kind})
    except Exception as e:
        validated.append({"ok": False, "error": str(e).splitlines()[0][:200]})
outgoing = []
for event, payload in [
    ("job.update", dict(job_id="job-1", status="progress", title="Compare docks", progress_pct=45.0, source="opendive")),
    ("hermes.status", dict(available=True, url="http://127.0.0.1:8642", mcp_active=True, rate_limited=False)),
]:
    try:
        outgoing.append(P.encode(event, **payload))
    except Exception as e:
        outgoing.append("ERR " + str(e).splitlines()[0][:200])
launch = None
try:
    from opendive_daemon import main as M
    if "hermes_api_key" in M.Launch.model_fields:
        M.Launch.model_validate_json('{"token":"' + "ab" * 32 + '","openrouter_api_key":"","hermes_api_key":"k"}')
        launch = True
except Exception as e:
    launch = "ERR " + type(e).__name__
print(json.dumps({"v14": True, "validated": validated, "outgoing": outgoing, "launch": launch}))
"""#

    private func runDaemon(_ lines: [String]) throws -> [String: Any] {
        guard ProcessInfo.processInfo.environment["OPENDIVE_SKIP_DAEMON_WIRE"] == nil else { throw XCTSkip("OPENDIVE_SKIP_DAEMON_WIRE set") }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard let uv = ["/opt/homebrew/bin/uv", "/usr/local/bin/uv", "\(home)/.local/bin/uv", "\(home)/.cargo/bin/uv"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { throw XCTSkip("uv not installed") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: uv)
        process.arguments = ["run", "--offline", "--project", Self.daemonDir.path, "python", "-c", Self.script]
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "OPENROUTER_API_KEY")
        process.environment = env
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        stdin.fileHandleForWriting.write(Data(lines.joined(separator: "\n").utf8))
        try stdin.fileHandleForWriting.close()
        let out = stdout.fileHandleForReading.readDataToEndOfFile()
        let err = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw XCTSkip("daemon env unavailable (exit \(process.terminationStatus)): \(String(decoding: err.suffix(300), as: UTF8.self))")
        }
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: out) as? [String: Any])
        guard result["v14"] as? Bool == true else { throw XCTSkip("daemon protocol is pre-v1.4") }
        return result
    }

    func testAppV14MessagesPassStrictValidationAndDaemonMessagesDecode() throws {
        let start = SessionStartPayload.make(mode: .act, speed: .normal, display: display, pttEnabled: false, ttsEnabled: true,
                                             daemonCapabilities: Capability.all, hermes: HermesSessionOptions(listeningWindowS: 120))
        let lines = [
            try EnvelopeCodec.encode(type: MessageType.sessionStart, payload: start),
            try EnvelopeCodec.encode(type: MessageType.jobCancel, payload: JobCancelPayload(jobId: "job-1")),
            try EnvelopeCodec.encode(type: MessageType.jobSteer, payload: JobSteerPayload(jobId: "job-1", instruction: "Under $300")),
            try EnvelopeCodec.encode(type: MessageType.presenceUpdate,
                                     payload: PresenceUpdatePayload(screenLocked: false, otherMicActive: true, hidIdleS: 12.4,
                                                                    listeningWindowExpired: false, tsMs: 1_797_280_000_000)),
            try EnvelopeCodec.encode(type: MessageType.presenceUpdate, payload: PresenceUpdatePayload(hidIdleS: 0)),
        ]
        let output = try runDaemon(lines)
        let validated = try XCTUnwrap(output["validated"] as? [[String: Any]])
        XCTAssertEqual(validated.count, lines.count)
        for (i, row) in validated.enumerated() {
            XCTAssertEqual(row["ok"] as? Bool, true, "line \(i) rejected: \(row["error"] ?? "")")
        }
        let outgoing = try XCTUnwrap(output["outgoing"] as? [String])
        if let job = outgoing.first, !job.hasPrefix("ERR") {
            let p = try EnvelopeCodec.payload(JobUpdatePayload.self, from: job)
            XCTAssertEqual(p.statusValue, .progress)
            XCTAssertEqual(p.progressPct, 45)
        }
        // Launch.hermes_api_key (Codex Batch 2): validated when the daemon has it, else nil.
        if let launch = output["launch"] as? String { XCTFail("daemon Launch rejected hermes_api_key: \(launch)") }
        if outgoing.count > 1, !outgoing[1].hasPrefix("ERR") {
            XCTAssertEqual(try EnvelopeCodec.payload(HermesStatusPayload.self, from: outgoing[1]).mcpActive, true)
        }
    }
}

// MARK: - Batch 2: standby link (negotiated WebSocket while idle)

final class StandbyLinkTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_797_280_000)

    private func change(_ state: SessionState, _ reason: String, source: TaskSource? = nil) -> StateChangedPayload {
        StateChangedPayload(state: state, previous: nil, reason: reason, source: source)
    }

    private func readyLink() -> StandbyLink {
        var link = StandbyLink()
        link.connected(daemonCapabilities: Capability.all)
        return link
    }

    func testAutoConnectInStandbyIsReadyWithNothingSent() {
        var link = StandbyLink()
        XCTAssertEqual(link.phase, .disconnected)
        XCTAssertFalse(link.linkAlive)
        link.connected(daemonCapabilities: Capability.all)
        XCTAssertEqual(link.phase, .ready, "the daemon registers the socket with its MCP broker on connect")
        XCTAssertTrue(link.linkAlive)
        XCTAssertFalse(link.standbyCaptureActive, "standby = no capture")
        XCTAssertFalse(link.autonomousAwake)
    }

    func testPreV14DaemonIsUnsupported() {
        var link = StandbyLink()
        link.connected(daemonCapabilities: Capability.core)
        XCTAssertEqual(link.phase, .unsupported)
        XCTAssertFalse(link.linkAlive)
        link.connected(daemonCapabilities: nil)
        XCTAssertEqual(link.phase, .unsupported)
    }

    func testEndingAVoiceSessionKeepsTheLinkAndReconnectRestoresIt() {
        var link = readyLink()
        link.userSessionStarted()
        for reason in ["user_hotkey", "esc_esc", "stop_button", "listening_window"] {
            XCTAssertEqual(link.stateChanged(change(.idle, reason), localState: .listening), [])
            XCTAssertEqual(link.phase, .ready, "stopping a session never drops the standby link (\(reason))")
        }
        XCTAssertEqual(link.disconnected(), [])
        XCTAssertEqual(link.phase, .disconnected)
        link.connected(daemonCapabilities: Capability.all)
        XCTAssertTrue(link.linkAlive)
    }

    func testReadOnlyObserveInStandbyStartsCaptureOnlyNeverTheMic() {
        var link = readyLink()
        let first = link.frameRequested(at: t0, sessionActive: false)
        XCTAssertEqual(first, [.startCapture])
        XCTAssertEqual(link.frameRequested(at: t0 + 1, sessionActive: false), [], "one capture lease for a burst")
        XCTAssertEqual(link.tick(at: t0 + 1 + StandbyLink.captureGrace - 0.1), [])
        XCTAssertEqual(link.tick(at: t0 + 1 + StandbyLink.captureGrace), [.stopCapture])
        XCTAssertFalse(link.standbyCaptureActive)
        XCTAssertEqual(link.tick(at: t0 + 100), [])
        XCTAssertEqual(link.frameRequested(at: t0 + 200, sessionActive: true), [], "a session owns its own capture")
        // The effect enum has no microphone case: standby can only ever toggle capture or wake / settle the orb.
        for effect in first { XCTAssertTrue([StandbyEffect.startCapture, .stopCapture].contains(effect)) }
    }

    func testDisconnectStopsStandbyCapture() {
        var link = readyLink()
        _ = link.frameRequested(at: t0, sessionActive: false)
        XCTAssertEqual(link.disconnected(), [.stopCapture])
    }

    func testAutonomousWakeFromStandbyAndSettleBackWithTheLinkAlive() {
        var link = readyLink()
        _ = link.frameRequested(at: t0, sessionActive: false) // an observe was running

        XCTAssertEqual(link.stateChanged(change(.thinking, "mcp_goal", source: .hermesCron), localState: .idle), [.wakeOrb(.hermesCron)])
        XCTAssertTrue(link.autonomousAwake)
        XCTAssertFalse(link.standbyCaptureActive, "the run's capture takes over from the standby lease")
        XCTAssertEqual(link.frameRequested(at: t0 + 1, sessionActive: false), [], "frames during the run use the run's capture")
        XCTAssertEqual(link.stateChanged(change(.acting, "acting", source: .hermesCron), localState: .thinking), [])

        XCTAssertEqual(link.stateChanged(change(.idle, "task_complete", source: .hermesCron), localState: .acting), [.settle])
        XCTAssertFalse(link.autonomousAwake)
        XCTAssertEqual(link.phase, .ready)
        XCTAssertTrue(link.linkAlive, "the WebSocket stays up after the run")
        XCTAssertEqual(link.frameRequested(at: t0 + 10, sessionActive: false), [.startCapture], "the next observe gets a fresh lease")
    }

    func testAnnotateWakeAndListeningSettle() {
        var link = readyLink()
        XCTAssertEqual(link.stateChanged(change(.guiding, "mcp_annotate", source: .hermesCli), localState: .idle), [.wakeOrb(.hermesCli)])
        XCTAssertEqual(link.stateChanged(change(.listening, "mcp_done"), localState: .guiding), [.settle])
        // The person's own commands never wake through the standby path.
        XCTAssertEqual(link.stateChanged(change(.thinking, "user", source: .user), localState: .idle), [])
        // A user session started during a run takes over from the autonomous wake.
        _ = link.stateChanged(change(.acting, "mcp_goal", source: .mcp), localState: .idle)
        link.userSessionStarted()
        XCTAssertFalse(link.autonomousAwake)
    }
}

// MARK: - Batch 2: launch line and daemon environment

final class LaunchLineTests: XCTestCase {
    private let token = String(repeating: "ab", count: 32)

    private func decode(_ line: String) throws -> [String: Any] {
        XCTAssertTrue(line.hasSuffix("\n"))
        return try object(Data(line.dropLast().utf8))
    }

    func testLaunchLineIsUnchangedWithoutAHermesKey() throws {
        let line = Handshake.stdinLine(token: token, openRouterAPIKey: "sk-or-test")
        XCTAssertEqual(line, #"{"openrouter_api_key":"sk-or-test","token":"\#(token)"}"# + "\n")
        XCTAssertEqual(Handshake.stdinLine(token: token, openRouterAPIKey: nil, hermesAPIKey: nil),
                       #"{"openrouter_api_key":"","token":"\#(token)"}"# + "\n")
        XCTAssertEqual(try decode(Handshake.stdinLine(token: token, openRouterAPIKey: nil, hermesAPIKey: "   ")).count, 2,
                       "a blank key is omitted so pre-Batch-2 daemons (extra=forbid) still launch")
    }

    func testLaunchLineCarriesTheOptionalHermesKey() throws {
        let line = Handshake.stdinLine(token: token, openRouterAPIKey: "sk-or-test", hermesAPIKey: " hermes-local-key \n")
        let json = try decode(line)
        XCTAssertEqual(json["hermes_api_key"] as? String, "hermes-local-key")
        XCTAssertEqual(json["openrouter_api_key"] as? String, "sk-or-test")
        XCTAssertEqual(json["token"] as? String, token)
        XCTAssertEqual(Set(json.keys), ["token", "openrouter_api_key", "hermes_api_key"])
        XCTAssertEqual(line.filter { $0 == "\n" }.count, 1, "exactly one line")
    }
}

final class DaemonLaunchEnvironmentTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("opendive-launch-env-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testOfflineFlagsOnlyWhenEverythingIsLocal() {
        let base = ["PATH": "/usr/bin"]
        let all = DaemonLaunchEnvironment.apply(to: base, modelsCached: true, environmentSynced: true, offlineAllowed: true)
        XCTAssertEqual(all["HF_HUB_OFFLINE"], "1")
        XCTAssertEqual(all["UV_OFFLINE"], "1")
        let firstRun = DaemonLaunchEnvironment.apply(to: base, modelsCached: false, environmentSynced: false, offlineAllowed: true)
        XCTAssertEqual(firstRun, base, "a first run keeps downloads working")
        let modelsOnly = DaemonLaunchEnvironment.apply(to: base, modelsCached: true, environmentSynced: false, offlineAllowed: true)
        XCTAssertEqual(modelsOnly["HF_HUB_OFFLINE"], "1")
        XCTAssertNil(modelsOnly["UV_OFFLINE"])
        XCTAssertEqual(DaemonLaunchEnvironment.apply(to: base, modelsCached: true, environmentSynced: true, offlineAllowed: false), base,
                       "after an offline launch failed, retry online")
        let explicit = DaemonLaunchEnvironment.apply(to: ["UV_OFFLINE": "0", "HF_HUB_OFFLINE": "0"], modelsCached: true,
                                                     environmentSynced: true, offlineAllowed: true)
        XCTAssertEqual(explicit["UV_OFFLINE"], "0", "the user's own value wins")
        XCTAssertEqual(explicit["HF_HUB_OFFLINE"], "0")
    }

    func testHubCacheDirectoryResolution() {
        XCTAssertEqual(DaemonLaunchEnvironment.hubCacheDirectory(env: [:], home: "/Users/u"), "/Users/u/.cache/huggingface/hub")
        XCTAssertEqual(DaemonLaunchEnvironment.hubCacheDirectory(env: ["HF_HOME": "/data/hf"], home: "/Users/u"), "/data/hf/hub")
        XCTAssertEqual(DaemonLaunchEnvironment.hubCacheDirectory(env: ["HF_HOME": "/data/hf", "HF_HUB_CACHE": "/fast/hub"], home: "/x"),
                       "/fast/hub")
        XCTAssertEqual(DaemonLaunchEnvironment.repoDirectoryName("mlx-community/Kokoro-82M-bf16"), "models--mlx-community--Kokoro-82M-bf16")
    }

    func testModelsCachedNeedsEverySnapshot() throws {
        let hub = root.appendingPathComponent("hub")
        XCTAssertFalse(DaemonLaunchEnvironment.modelsCached(hubDirectory: hub.path))
        for (i, repo) in DaemonLaunchEnvironment.requiredModels.enumerated() {
            let snapshots = hub.appendingPathComponent(DaemonLaunchEnvironment.repoDirectoryName(repo)).appendingPathComponent("snapshots")
            try FileManager.default.createDirectory(at: snapshots, withIntermediateDirectories: true)
            XCTAssertFalse(DaemonLaunchEnvironment.modelsCached(hubDirectory: hub.path), "empty snapshots/ is not cached (\(i))")
            try FileManager.default.createDirectory(at: snapshots.appendingPathComponent("abc123"), withIntermediateDirectories: true)
        }
        XCTAssertTrue(DaemonLaunchEnvironment.modelsCached(hubDirectory: hub.path))
    }

    func testEnvironmentSyncedNeedsVenvAndLock() throws {
        let daemon = root.appendingPathComponent("daemon")
        try FileManager.default.createDirectory(at: daemon.appendingPathComponent(".venv"), withIntermediateDirectories: true)
        XCTAssertFalse(DaemonLaunchEnvironment.environmentSynced(daemonDirectory: daemon.path))
        try Data("home = /usr".utf8).write(to: daemon.appendingPathComponent(".venv/pyvenv.cfg"))
        XCTAssertFalse(DaemonLaunchEnvironment.environmentSynced(daemonDirectory: daemon.path))
        try Data("version = 1".utf8).write(to: daemon.appendingPathComponent("uv.lock"))
        XCTAssertTrue(DaemonLaunchEnvironment.environmentSynced(daemonDirectory: daemon.path))
    }
}
