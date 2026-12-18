// ABOUTME: Pure standby-link logic: the daemon WebSocket stays up while the app idles in the menu bar (no mic, no
// ABOUTME: capture), short-lived standby capture for read-only MCP observes, and autonomous wake / settle back to standby.

import Foundation

/// Side effects the coordinator performs. There is deliberately no microphone effect: standby never opens the mic.
public enum StandbyEffect: Equatable, Sendable {
    /// Start screen capture on the selected display (no session, no mic).
    case startCapture
    /// Stop standby capture.
    case stopCapture
    /// An autonomous run left IDLE: show the orb with this source pill and arm every takeover path.
    case wakeOrb(TaskSource?)
    /// The autonomous run ended: settle back to standby (capture off, orb per the standby preference). Link stays up.
    case settle
}

public struct StandbyLink: Equatable, Sendable {
    public enum Phase: String, Equatable, Sendable {
        /// No WebSocket.
        case disconnected
        /// Socket up with an `mcp_broker` daemon. The daemon registers the app with its MCP broker when the socket opens
        /// (standby capabilities); `session.start` later widens them for the person's own session.
        case ready
        /// The daemon does not offer `mcp_broker` (pre-v1.4): nothing to negotiate in standby.
        case unsupported
    }

    /// Standby capture stays up this long after the last read-only frame request, then stops.
    public static let captureGrace: TimeInterval = 6

    public private(set) var phase: Phase = .disconnected
    /// Standby capture is running for read-only observes (not for a session or an autonomous run).
    public private(set) var standbyCaptureActive = false
    public private(set) var lastFrameRequest: Date?
    /// An autonomous run woke the app from standby and has not ended yet.
    public private(set) var autonomousAwake = false

    public init() {}

    /// The WebSocket is up and the link can carry MCP traffic.
    public var linkAlive: Bool { phase == .ready }

    // MARK: Connection

    /// WebSocket connected. Nothing to send: no `session.start` in standby (that would open the daemon's listening
    /// state, and its `session.stop` would arm the 8 s post-stop lockout against Hermes / MCP).
    public mutating func connected(daemonCapabilities: [String]?) {
        phase = daemonCapabilities?.contains(Capability.mcpBroker) == true ? .ready : .unsupported
    }

    public mutating func disconnected() -> [StandbyEffect] {
        phase = .disconnected
        autonomousAwake = false
        return stopStandbyCapture()
    }

    /// The person started a session: standby capture hands over to the session's own capture.
    public mutating func userSessionStarted() {
        standbyCaptureActive = false
        lastFrameRequest = nil
        autonomousAwake = false
    }

    // MARK: Daemon state

    /// Standby effects of a `state.changed` (every change is applied to the UI as before).
    /// - Parameter localState: the app's state before this change.
    public mutating func stateChanged(_ p: StateChangedPayload, localState: SessionState) -> [StandbyEffect] {
        if AutonomousRunPolicy.wakesFromIdle(localState: localState, incoming: p.state, source: p.sourceValue) {
            autonomousAwake = true
            // The run's own capture takes over from any standby capture lease.
            standbyCaptureActive = false
            lastFrameRequest = nil
            return [.wakeOrb(p.sourceValue)]
        }
        if autonomousAwake, p.state == .idle || (p.state == .listening && p.sourceValue?.isAutonomous != true) {
            autonomousAwake = false
            return [.settle]
        }
        return []
    }

    // MARK: Read-only observe in standby

    /// `perception.request_frame` arrived. In standby (no session, no autonomous run) capture starts for it — never the mic.
    public mutating func frameRequested(at now: Date, sessionActive: Bool) -> [StandbyEffect] {
        guard !sessionActive, !autonomousAwake else { return [] }
        lastFrameRequest = now
        guard !standbyCaptureActive else { return [] }
        standbyCaptureActive = true
        return [.startCapture]
    }

    /// Periodic check: stop standby capture once no observe has asked for a frame for `captureGrace`.
    public mutating func tick(at now: Date) -> [StandbyEffect] {
        guard standbyCaptureActive, let last = lastFrameRequest, now.timeIntervalSince(last) >= Self.captureGrace else { return [] }
        return stopStandbyCapture()
    }

    private mutating func stopStandbyCapture() -> [StandbyEffect] {
        guard standbyCaptureActive else { return [] }
        standbyCaptureActive = false
        lastFrameRequest = nil
        return [.stopCapture]
    }
}

// MARK: - Daemon launch environment

/// Offline flags for the daemon process: skip uv / Hugging Face network checks (multi-second cold-start hangs) only when
/// everything they would fetch is already on disk. Values the user set explicitly are never touched.
public enum DaemonLaunchEnvironment {
    /// Voice models the daemon loads from the Hugging Face cache (Silero ships inside its pip package).
    public static let requiredModels = ["mlx-community/whisper-large-v3-turbo", "mlx-community/Kokoro-82M-bf16"]

    /// `HF_HUB_CACHE`, else `$HF_HOME/hub`, else `~/.cache/huggingface/hub`.
    public static func hubCacheDirectory(env: [String: String], home: String) -> String {
        if let hub = env["HF_HUB_CACHE"], !hub.isEmpty { return hub }
        if let hf = env["HF_HOME"], !hf.isEmpty { return (hf as NSString).appendingPathComponent("hub") }
        return (home as NSString).appendingPathComponent(".cache/huggingface/hub")
    }

    /// Cache folder of one repo: `models--org--name`.
    public static func repoDirectoryName(_ repo: String) -> String {
        "models--" + repo.replacingOccurrences(of: "/", with: "--")
    }

    /// - Parameters:
    ///   - modelsCached: every `requiredModels` repo has a non-empty `snapshots/` folder.
    ///   - environmentSynced: the daemon's `.venv` exists next to its `uv.lock`.
    ///   - offlineAllowed: false after an offline launch died before READY (retry online).
    public static func apply(to env: [String: String], modelsCached: Bool, environmentSynced: Bool,
                             offlineAllowed: Bool) -> [String: String] {
        guard offlineAllowed else { return env }
        var out = env
        if modelsCached, out["HF_HUB_OFFLINE"] == nil { out["HF_HUB_OFFLINE"] = "1" }
        if environmentSynced, out["UV_OFFLINE"] == nil { out["UV_OFFLINE"] = "1" }
        return out
    }

    /// File-system probe for `modelsCached`.
    public static func modelsCached(hubDirectory: String, fileManager: FileManager = .default) -> Bool {
        requiredModels.allSatisfy { repo in
            let snapshots = ((hubDirectory as NSString).appendingPathComponent(repoDirectoryName(repo)) as NSString)
                .appendingPathComponent("snapshots")
            return ((try? fileManager.contentsOfDirectory(atPath: snapshots)) ?? []).contains { !$0.hasPrefix(".") }
        }
    }

    /// File-system probe for `environmentSynced`.
    public static func environmentSynced(daemonDirectory: String, fileManager: FileManager = .default) -> Bool {
        let dir = daemonDirectory as NSString
        return fileManager.fileExists(atPath: dir.appendingPathComponent(".venv/pyvenv.cfg"))
            && fileManager.fileExists(atPath: dir.appendingPathComponent("uv.lock"))
    }
}
