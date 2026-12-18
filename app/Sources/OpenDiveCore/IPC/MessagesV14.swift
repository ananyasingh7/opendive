// ABOUTME: IPC v1.4 payloads (docs/IPC_CONTRACT.md §6.5, `hermes_bridge`): job.update / job.cancel / job.steer,
// ABOUTME: hermes.status, presence.update, origin/route enums, and the capability negotiation that gates v1.4 fields.

import Foundation

extension MessageType {
    /// Daemon → app: background Hermes job lifecycle / progress.
    public static let jobUpdate = "job.update"
    /// App → daemon: cancel a running or queued background job.
    public static let jobCancel = "job.cancel"
    /// App → daemon: follow-up instruction for an active, steerable job.
    public static let jobSteer = "job.steer"
    /// Daemon → app: local Hermes Runs API + MCP broker availability.
    public static let hermesStatus = "hermes.status"
    /// App → daemon: local presence signals (screen lock, display sleep, other mic users, HID idle, listening window).
    public static let presenceUpdate = "presence.update"
}

extension Capability {
    /// v1.4: background Hermes jobs, gateway status, Decisions routing config, presence signals.
    public static let hermesBridge = "hermes_bridge"
    /// v1.4: the local `0600` Unix-socket MCP broker (Hermes CLI / WebUI / cron → OpenDive desktop goals).
    public static let mcpBroker = "mcp_broker"
    /// v1.1–v1.3 extensions (what every daemon since v1.3 advertises).
    public static let core = [postActionPush, roiCapture, frameTiming, reactiveReflex, turnOutcomes, appIntrospection, nativeCommands]
    public static let v14 = [hermesBridge, mcpBroker]

    /// True when the daemon's `OPENDIVE_READY` advertised the Hermes bridge. Only then may the app send v1.4 fields and
    /// messages: v1.0–v1.3 daemons validate with `extra="forbid"` and would reject an unknown `session.start` key.
    public static func hermesBridgeNegotiated(daemon: [String]?) -> Bool {
        daemon?.contains(hermesBridge) == true
    }
}

// MARK: - Shared enums

/// Who initiated the run on screen (`state.changed.source`, `turn.outcome.source`). nil / absent = legacy / unspecified.
public enum TaskSource: String, Codable, Sendable, CaseIterable {
    case user
    case hermesCli = "hermes_cli"
    case hermesWebui = "hermes_webui"
    case hermesCron = "hermes_cron"
    case mcp

    /// Anything not started by the person at this Mac is autonomous: the orb wakes with a source pill and every
    /// physical-input takeover path is armed.
    public var isAutonomous: Bool { self != .user }
}

/// Origin of a background Hermes job (`job.update.source`).
public enum JobSource: String, Codable, Sendable, CaseIterable {
    case opendive
    case hermesCli = "hermes_cli"
    case hermesWebui = "hermes_webui"
    case hermesCron = "hermes_cron"
}

public enum JobStatus: String, Codable, Sendable, CaseIterable {
    case queued, running, progress, steering
    case needsInput = "needs_input"
    case completed, failed, cancelled

    public var isTerminal: Bool { self == .completed || self == .failed || self == .cancelled }
}

/// `turn.outcome.route` (v1.4): which lane the turn router chose.
public enum TurnRoute: String, Codable, Sendable, CaseIterable {
    case instant
    case screenGui = "screen_gui"
    case hermesBackground = "hermes_background"
    case hybridScreenToHermes = "hybrid_screen_to_hermes"
    case steerActiveJob = "steer_active_job"
    case cancelActiveJob = "cancel_active_job"
    case quickAnswer = "quick_answer"
    case ambientRejected = "ambient_rejected"
    case mcpGoal = "mcp_goal"
}

// MARK: - Daemon → App

/// `job.update`. Enum-valued fields are kept as raw strings so a value added later by the daemon still decodes
/// (`statusValue` / `sourceValue` are nil then); defaults follow the schema.
public struct JobUpdatePayload: Codable, Equatable, Sendable {
    public var jobId: String
    public var status: String
    public var title: String
    public var originTurnId: String?
    public var detail: String?
    /// 0…100.
    public var progressPct: Double?
    public var summary: String?
    public var artifactPaths: [String]
    public var canSteer: Bool
    public var canCancel: Bool
    public var source: String?
    public var error: String?
    public var tsMs: Int64?

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
        case status, title, detail, summary, source, error
        case originTurnId = "origin_turn_id"
        case progressPct = "progress_pct"
        case artifactPaths = "artifact_paths"
        case canSteer = "can_steer"
        case canCancel = "can_cancel"
        case tsMs = "ts_ms"
    }

    public init(jobId: String, status: JobStatus, title: String, originTurnId: String? = nil, detail: String? = nil,
                progressPct: Double? = nil, summary: String? = nil, artifactPaths: [String] = [], canSteer: Bool = true,
                canCancel: Bool = true, source: JobSource? = nil, error: String? = nil, tsMs: Int64? = nil) {
        self.jobId = jobId
        self.status = status.rawValue
        self.title = title
        self.originTurnId = originTurnId
        self.detail = detail
        self.progressPct = progressPct
        self.summary = summary
        self.artifactPaths = artifactPaths
        self.canSteer = canSteer
        self.canCancel = canCancel
        self.source = source?.rawValue
        self.error = error
        self.tsMs = tsMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        jobId = try c.decode(String.self, forKey: .jobId)
        status = try c.decode(String.self, forKey: .status)
        title = try c.decode(String.self, forKey: .title)
        originTurnId = try c.decodeIfPresent(String.self, forKey: .originTurnId)
        detail = try c.decodeIfPresent(String.self, forKey: .detail)
        progressPct = try c.decodeIfPresent(Double.self, forKey: .progressPct)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        artifactPaths = try c.decodeIfPresent([String].self, forKey: .artifactPaths) ?? []
        canSteer = try c.decodeIfPresent(Bool.self, forKey: .canSteer) ?? true
        canCancel = try c.decodeIfPresent(Bool.self, forKey: .canCancel) ?? true
        source = try c.decodeIfPresent(String.self, forKey: .source)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        tsMs = try c.decodeIfPresent(Int64.self, forKey: .tsMs)
    }

    public var statusValue: JobStatus? { JobStatus(rawValue: status) }
    public var sourceValue: JobSource? { source.flatMap(JobSource.init(rawValue:)) }
}

/// `hermes.status`.
public struct HermesStatusPayload: Codable, Equatable, Sendable {
    public var available: Bool
    public var url: String?
    public var model: String?
    public var mcpActive: Bool?
    public var rateLimited: Bool?
    public var detail: String?
    public var tsMs: Int64?

    enum CodingKeys: String, CodingKey {
        case available, url, model, detail
        case mcpActive = "mcp_active"
        case rateLimited = "rate_limited"
        case tsMs = "ts_ms"
    }

    public init(available: Bool, url: String? = nil, model: String? = nil, mcpActive: Bool? = nil, rateLimited: Bool? = nil,
                detail: String? = nil, tsMs: Int64? = nil) {
        self.available = available
        self.url = url
        self.model = model
        self.mcpActive = mcpActive
        self.rateLimited = rateLimited
        self.detail = detail
        self.tsMs = tsMs
    }
}

// MARK: - App → Daemon

/// `job.cancel`. Wait for the terminal `job.update` before showing the job as finished.
public struct JobCancelPayload: Codable, Equatable, Sendable {
    public var jobId: String
    public var reason: String?

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
        case reason
    }

    public init(jobId: String, reason: String? = "user_cancel") {
        self.jobId = jobId
        self.reason = reason
    }
}

/// `job.steer`.
public struct JobSteerPayload: Codable, Equatable, Sendable {
    public var jobId: String
    public var instruction: String

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
        case instruction
    }

    public init(jobId: String, instruction: String) {
        self.jobId = jobId
        self.instruction = instruction
    }
}

/// `presence.update`: every field optional; nil fields are omitted from the wire. No audio or content ever leaves the Mac.
public struct PresenceUpdatePayload: Codable, Equatable, Sendable {
    public var screenLocked: Bool?
    public var displayAsleep: Bool?
    public var otherMicActive: Bool?
    /// Seconds since the last physical HID event (≥ 0).
    public var hidIdleS: Double?
    public var listeningWindowExpired: Bool?
    public var tsMs: Int64?

    enum CodingKeys: String, CodingKey {
        case screenLocked = "screen_locked"
        case displayAsleep = "display_asleep"
        case otherMicActive = "other_mic_active"
        case hidIdleS = "hid_idle_s"
        case listeningWindowExpired = "listening_window_expired"
        case tsMs = "ts_ms"
    }

    public init(screenLocked: Bool? = nil, displayAsleep: Bool? = nil, otherMicActive: Bool? = nil, hidIdleS: Double? = nil,
                listeningWindowExpired: Bool? = nil, tsMs: Int64? = nil) {
        self.screenLocked = screenLocked
        self.displayAsleep = displayAsleep
        self.otherMicActive = otherMicActive
        self.hidIdleS = hidIdleS.map { max(0, $0) }
        self.listeningWindowExpired = listeningWindowExpired
        self.tsMs = tsMs
    }
}

// Brief / schema names for the same types.
public typealias JobUpdateMessage = JobUpdatePayload
public typealias JobCancelMessage = JobCancelPayload
public typealias JobSteerMessage = JobSteerPayload
public typealias HermesStatusMessage = HermesStatusPayload
public typealias PresenceUpdateMessage = PresenceUpdatePayload

// MARK: - v1.4 session.start options

/// The v1.4 `session.start` options, sent only to a daemon that negotiated `hermes_bridge`.
public struct HermesSessionOptions: Equatable, Sendable {
    public static let defaultURL = "http://127.0.0.1:8642"
    public static let defaultDecisionModel = "typesafe/jev-1.16"
    public static let defaultListeningWindowS = 45

    public var hermesEnabled: Bool
    public var hermesUrl: String
    public var decisionEnabled: Bool
    public var decisionModel: String
    public var ambientGateEnabled: Bool
    /// 0 = listening window off.
    public var listeningWindowS: Int

    public init(hermesEnabled: Bool = true, hermesUrl: String = defaultURL, decisionEnabled: Bool = true,
                decisionModel: String = defaultDecisionModel, ambientGateEnabled: Bool = true,
                listeningWindowS: Int = defaultListeningWindowS) {
        self.hermesEnabled = hermesEnabled
        self.hermesUrl = hermesUrl
        self.decisionEnabled = decisionEnabled
        self.decisionModel = decisionModel
        self.ambientGateEnabled = ambientGateEnabled
        self.listeningWindowS = max(0, listeningWindowS)
    }

    /// Accepts only http(s) URLs on a loopback host (the gateway is local-only by design); nil otherwise.
    public static func loopbackURL(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), !raw.isEmpty, let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), ["127.0.0.1", "localhost", "::1"].contains(host) else { return nil }
        return raw
    }
}

extension SessionStartPayload {
    /// The `session.start` this app sends: v1.4 caps + options only when the daemon negotiated `hermes_bridge`, so a
    /// v1.0–v1.3 daemon receives a payload it accepts byte-for-byte as before.
    public static func make(mode: SessionMode, speed: SpeedMode, display: DisplayDescriptor, pttEnabled: Bool,
                            ttsEnabled: Bool, daemonCapabilities: [String]?, hermes: HermesSessionOptions) -> SessionStartPayload {
        let bridge = Capability.hermesBridgeNegotiated(daemon: daemonCapabilities)
        var payload = SessionStartPayload(mode: mode, speed: speed, display: display, pttEnabled: pttEnabled,
                                          ttsEnabled: ttsEnabled, capabilities: bridge ? Capability.all : Capability.core)
        guard bridge else { return payload }
        payload.hermesEnabled = hermes.hermesEnabled
        payload.hermesUrl = hermes.hermesUrl
        payload.decisionEnabled = hermes.decisionEnabled
        payload.decisionModel = hermes.decisionModel
        payload.ambientGateEnabled = hermes.ambientGateEnabled
        payload.listeningWindowS = hermes.listeningWindowS
        return payload
    }
}

extension StateChangedPayload {
    public var sourceValue: TaskSource? { source.flatMap(TaskSource.init(rawValue:)) }
}

extension TurnOutcomePayload {
    public var routeValue: TurnRoute? { route.flatMap(TurnRoute.init(rawValue:)) }
    public var sourceValue: TaskSource? { source.flatMap(TaskSource.init(rawValue:)) }
}
