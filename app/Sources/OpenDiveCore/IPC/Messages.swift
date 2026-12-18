// ABOUTME: Typed payloads for every JSON message in docs/IPC_CONTRACT.md §6.
// ABOUTME: Field names map 1:1 to the contract's snake_case keys.

import Foundation

// MARK: - Shared

public enum SessionMode: String, Codable, Sendable, CaseIterable {
    case act, guide
}

public enum SpeedMode: String, Codable, Sendable, CaseIterable {
    case normal, fastest
}

public struct DisplayDescriptor: Codable, Equatable, Sendable {
    public var id: UInt32
    public var name: String
    /// Logical (point) width.
    public var width: Int
    /// Logical (point) height.
    public var height: Int
    public var scale: Double

    public init(id: UInt32, name: String, width: Int, height: Int, scale: Double) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.scale = scale
    }
}

// MARK: - App → Daemon

public struct SessionStartPayload: Codable, Equatable, Sendable {
    public var mode: SessionMode
    public var speed: SpeedMode
    public var display: DisplayDescriptor
    public var pttEnabled: Bool
    /// v1.1 (§6.1): spoken (TTS) responses on/off. Daemon default is `true` when omitted.
    public var ttsEnabled: Bool?
    /// v1.1 (§6.1): extensions this app supports; the daemon only sends what is advertised here.
    public var capabilities: [String]?
    // v1.4 (`hermes_bridge`, §6.1): nil fields are omitted, so v1.0–v1.3 daemons see the payload they always did.
    public var hermesEnabled: Bool?
    public var hermesUrl: String?
    public var decisionEnabled: Bool?
    public var decisionModel: String?
    public var ambientGateEnabled: Bool?
    /// 0 = listening window off.
    public var listeningWindowS: Int?

    enum CodingKeys: String, CodingKey {
        case mode, speed, display, capabilities
        case pttEnabled = "ptt_enabled"
        case ttsEnabled = "tts_enabled"
        case hermesEnabled = "hermes_enabled"
        case hermesUrl = "hermes_url"
        case decisionEnabled = "decision_enabled"
        case decisionModel = "decision_model"
        case ambientGateEnabled = "ambient_gate_enabled"
        case listeningWindowS = "listening_window_s"
    }

    public init(mode: SessionMode, speed: SpeedMode, display: DisplayDescriptor, pttEnabled: Bool,
                ttsEnabled: Bool? = nil, capabilities: [String]? = nil, hermesEnabled: Bool? = nil, hermesUrl: String? = nil,
                decisionEnabled: Bool? = nil, decisionModel: String? = nil, ambientGateEnabled: Bool? = nil,
                listeningWindowS: Int? = nil) {
        self.mode = mode
        self.speed = speed
        self.display = display
        self.pttEnabled = pttEnabled
        self.ttsEnabled = ttsEnabled
        self.capabilities = capabilities
        self.hermesEnabled = hermesEnabled
        self.hermesUrl = hermesUrl
        self.decisionEnabled = decisionEnabled
        self.decisionModel = decisionModel
        self.ambientGateEnabled = ambientGateEnabled
        self.listeningWindowS = listeningWindowS
    }
}

public struct SessionReasonPayload: Codable, Equatable, Sendable {
    public var reason: String
    public init(reason: String) { self.reason = reason }
}

/// Any subset of mutable settings. `nil` fields are omitted from the wire.
public struct SessionConfigUpdatePayload: Codable, Equatable, Sendable {
    public var mode: SessionMode?
    public var speed: SpeedMode?
    public var model: String?
    public var openrouterApiKey: String?
    public var zdrOnly: Bool?
    public var sortLatency: Bool?
    public var spendCapUsd: Double?
    public var voice: String?
    public var pttEnabled: Bool?
    public var pttActive: Bool?
    public var micMuted: Bool?
    /// v1.1: spoken (TTS) responses on/off.
    public var ttsEnabled: Bool?
    public var localTextLog: Bool?
    public var display: DisplayDescriptor?

    enum CodingKeys: String, CodingKey {
        case mode, speed, model, voice, display
        case openrouterApiKey = "openrouter_api_key"
        case zdrOnly = "zdr_only"
        case sortLatency = "sort_latency"
        case spendCapUsd = "spend_cap_usd"
        case pttEnabled = "ptt_enabled"
        case pttActive = "ptt_active"
        case micMuted = "mic_muted"
        case ttsEnabled = "tts_enabled"
        case localTextLog = "local_text_log"
    }

    public init(
        mode: SessionMode? = nil, speed: SpeedMode? = nil, model: String? = nil,
        openrouterApiKey: String? = nil, zdrOnly: Bool? = nil, sortLatency: Bool? = nil,
        spendCapUsd: Double? = nil, voice: String? = nil, pttEnabled: Bool? = nil,
        pttActive: Bool? = nil, micMuted: Bool? = nil, ttsEnabled: Bool? = nil, localTextLog: Bool? = nil,
        display: DisplayDescriptor? = nil
    ) {
        self.mode = mode
        self.speed = speed
        self.model = model
        self.openrouterApiKey = openrouterApiKey
        self.zdrOnly = zdrOnly
        self.sortLatency = sortLatency
        self.spendCapUsd = spendCapUsd
        self.voice = voice
        self.pttEnabled = pttEnabled
        self.pttActive = pttActive
        self.micMuted = micMuted
        self.ttsEnabled = ttsEnabled
        self.localTextLog = localTextLog
        self.display = display
    }
}

/// v1.1 `audio.interrupt` (§6.1): the user silenced speech locally; the daemon cancels synthesis and drops queued audio.
public enum AudioInterruptReason: String, Codable, Sendable, CaseIterable {
    case userClick = "user_click"
    case userHotkey = "user_hotkey"
    case ttsMuted = "tts_muted"
    case userBargeIn = "user_barge_in"
}

public struct AudioInterruptPayload: Codable, Equatable, Sendable {
    public var reason: AudioInterruptReason
    public init(reason: AudioInterruptReason) { self.reason = reason }
}

public struct UserTextInputPayload: Codable, Equatable, Sendable {
    public var text: String
    public init(text: String) { self.text = text }
}

public enum OverrideKind: String, Codable, Sendable {
    case mouseMove = "mouse_move"
    case mouseClick = "mouse_click"
    case escEsc = "esc_esc"
    case stopButton = "stop_button"
}

public struct UserOverridePayload: Codable, Equatable, Sendable {
    public var kind: OverrideKind
    public var abortedBatchId: String?
    public var lastCompletedIndex: Int?

    enum CodingKeys: String, CodingKey {
        case kind
        case abortedBatchId = "aborted_batch_id"
        case lastCompletedIndex = "last_completed_index"
    }

    public init(kind: OverrideKind, abortedBatchId: String? = nil, lastCompletedIndex: Int? = nil) {
        self.kind = kind
        self.abortedBatchId = abortedBatchId
        self.lastCompletedIndex = lastCompletedIndex
    }
}

public enum ConfirmationDecision: String, Codable, Sendable {
    case approve, deny
    case cancelCountdown = "cancel_countdown"
    case executeNow = "execute_now"
}

public struct ConfirmationResponsePayload: Codable, Equatable, Sendable {
    public var requestId: String
    public var decision: ConfirmationDecision

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case decision
    }

    public init(requestId: String, decision: ConfirmationDecision) {
        self.requestId = requestId
        self.decision = decision
    }
}

public struct FrontmostAppInfo: Codable, Equatable, Sendable {
    public var name: String
    public var bundleId: String?
    public var windowTitle: String?

    enum CodingKeys: String, CodingKey {
        case name
        case bundleId = "bundle_id"
        case windowTitle = "window_title"
    }

    public init(name: String, bundleId: String?, windowTitle: String?) {
        self.name = name
        self.bundleId = bundleId
        self.windowTitle = windowTitle
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encode(bundleId, forKey: .bundleId)
        try c.encode(windowTitle, forKey: .windowTitle)
    }
}

public struct AXElementInfo: Codable, Equatable, Sendable {
    public var id: String
    public var role: String
    public var label: String?
    public var value: String?
    /// Normalized `[x1, y1, x2, y2]` in 0..1000.
    public var bounds: [Int]
    public var secure: Bool

    public init(id: String, role: String, label: String?, value: String?, bounds: [Int], secure: Bool) {
        self.id = id
        self.role = role
        self.label = label
        self.value = value
        self.bounds = bounds
        self.secure = secure
    }

    enum CodingKeys: String, CodingKey { case id, role, label, value, bounds, secure }

    /// Emits explicit `null` for label/value to match the contract example.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(role, forKey: .role)
        try c.encode(label, forKey: .label)
        try c.encode(value, forKey: .value)
        try c.encode(bounds, forKey: .bounds)
        try c.encode(secure, forKey: .secure)
    }
}

public struct RedactedRegionInfo: Codable, Equatable, Sendable {
    public var reason: String
    public var bounds: [Int]

    public init(reason: String, bounds: [Int]) {
        self.reason = reason
        self.bounds = bounds
    }
}

public enum FrameTrigger: String, Codable, Sendable {
    case onDemand = "on_demand"
    case diff
    case postAction = "post_action"
    case roi
    case reactiveEnd = "reactive_end"
}

public struct FrameMetaPayload: Codable, Equatable, Sendable {
    public var frameId: String
    public var mimeType: String
    public var displayId: UInt32
    public var width: Int
    public var height: Int
    public var trigger: FrameTrigger
    public var frontmostApp: FrontmostAppInfo?
    public var axElements: [AXElementInfo]
    public var redactedRegions: [RedactedRegionInfo]
    // v1.1 optional fields (§6.1); nil fields are omitted from the wire.
    public var batchId: String?
    public var observationId: String?
    public var roi: [Int]?
    public var basisFrameId: String?
    public var settleMs: Double?
    public var settled: Bool?
    public var timing: FrameTiming?

    enum CodingKeys: String, CodingKey {
        case frameId = "frame_id"
        case mimeType = "mime_type"
        case displayId = "display_id"
        case width, height, trigger
        case frontmostApp = "frontmost_app"
        case axElements = "ax_elements"
        case redactedRegions = "redacted_regions"
        case batchId = "batch_id"
        case observationId = "observation_id"
        case roi
        case basisFrameId = "basis_frame_id"
        case settleMs = "settle_ms"
        case settled, timing
    }

    public init(
        frameId: String, mimeType: String, displayId: UInt32, width: Int, height: Int,
        trigger: FrameTrigger, frontmostApp: FrontmostAppInfo?, axElements: [AXElementInfo],
        redactedRegions: [RedactedRegionInfo], batchId: String? = nil, observationId: String? = nil, roi: [Int]? = nil,
        basisFrameId: String? = nil, settleMs: Double? = nil, settled: Bool? = nil, timing: FrameTiming? = nil
    ) {
        self.batchId = batchId
        self.observationId = observationId
        self.roi = roi
        self.basisFrameId = basisFrameId
        self.settleMs = settleMs
        self.settled = settled
        self.timing = timing
        self.frameId = frameId
        self.mimeType = mimeType
        self.displayId = displayId
        self.width = width
        self.height = height
        self.trigger = trigger
        self.frontmostApp = frontmostApp
        self.axElements = axElements
        self.redactedRegions = redactedRegions
    }
}

public enum ActionStatus: String, Codable, Sendable {
    case ok, aborted, error
    case blockedGuideMode = "blocked_guide_mode"
}

public struct ActionResultPayload: Codable, Equatable, Sendable {
    public var actionId: String
    public var batchId: String?
    public var status: ActionStatus
    public var completedCount: Int
    public var elapsedMs: Int
    public var error: String?

    enum CodingKeys: String, CodingKey {
        case actionId = "action_id"
        case batchId = "batch_id"
        case status
        case completedCount = "completed_count"
        case elapsedMs = "elapsed_ms"
        case error
    }

    public init(actionId: String, batchId: String?, status: ActionStatus, completedCount: Int, elapsedMs: Int, error: String?) {
        self.actionId = actionId
        self.batchId = batchId
        self.status = status
        self.completedCount = completedCount
        self.elapsedMs = elapsedMs
        self.error = error
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(actionId, forKey: .actionId)
        try c.encode(batchId, forKey: .batchId)
        try c.encode(status, forKey: .status)
        try c.encode(completedCount, forKey: .completedCount)
        try c.encode(elapsedMs, forKey: .elapsedMs)
        try c.encode(error, forKey: .error)
    }
}

// MARK: - Daemon → App

public struct StateChangedPayload: Codable, Equatable, Sendable {
    public var state: SessionState
    public var previous: SessionState?
    public var reason: String?
    /// Human-readable explanation of why a turn ended (shown even when TTS is muted).
    public var message: String?
    /// The turn ended waiting for the user's answer.
    public var needsInput: Bool?
    /// v1.4: who started the run (`TaskSource` raw value). nil = unspecified / legacy daemon.
    public var source: String?
    /// v1.4: background Hermes job tied to this state, if any.
    public var activeJobId: String?
    /// v1.4: epoch ms until which the daemon refuses new desktop goals after a human stop (8 s post-stop lockout).
    public var lockoutUntilMs: Int64?

    enum CodingKeys: String, CodingKey {
        case state, previous, reason, message, source
        case needsInput = "needs_input"
        case activeJobId = "active_job_id"
        case lockoutUntilMs = "lockout_until_ms"
    }

    public init(state: SessionState, previous: SessionState? = nil, reason: String? = nil, message: String? = nil,
                needsInput: Bool? = nil, source: TaskSource? = nil, activeJobId: String? = nil, lockoutUntilMs: Int64? = nil) {
        self.state = state
        self.previous = previous
        self.reason = reason
        self.message = message
        self.needsInput = needsInput
        self.source = source?.rawValue
        self.activeJobId = activeJobId
        self.lockoutUntilMs = lockoutUntilMs
    }
}

public struct RequestFramePayload: Codable, Equatable, Sendable {
    public var reason: String
    public var maxEdge: Int?
    public var quality: Int?
    // v1.1 (§6.2)
    public var requestId: String?
    /// Defaults to true; false skips AX extraction and sends `ax_elements: []`.
    public var includeAx: Bool?
    /// `[x1, y1, x2, y2]` in viewport 0..1000.
    public var roi: [Int]?
    public var basisFrameId: String?

    enum CodingKeys: String, CodingKey {
        case reason
        case maxEdge = "max_edge"
        case quality
        case requestId = "request_id"
        case includeAx = "include_ax"
        case roi
        case basisFrameId = "basis_frame_id"
    }

    public init(reason: String, maxEdge: Int?, quality: Int?, requestId: String? = nil, includeAx: Bool? = nil,
                roi: [Int]? = nil, basisFrameId: String? = nil) {
        self.reason = reason
        self.maxEdge = maxEdge
        self.quality = quality
        self.requestId = requestId
        self.includeAx = includeAx
        self.roi = roi
        self.basisFrameId = basisFrameId
    }
}

public struct AudioLevelPayload: Codable, Equatable, Sendable {
    public var rms: Double
    public var speechProb: Double?
    public var isSpeaking: Bool?

    enum CodingKeys: String, CodingKey {
        case rms
        case speechProb = "speech_prob"
        case isSpeaking = "is_speaking"
    }
}

public struct STTTranscriptPayload: Codable, Equatable, Sendable {
    public var text: String
    public var final: Bool?
    public var latencyMs: Int?

    enum CodingKeys: String, CodingKey {
        case text, final
        case latencyMs = "latency_ms"
    }
}

public struct TelemetryPayload: Codable, Equatable, Sendable {
    public var promptTokens: Int?
    public var completionTokens: Int?
    public var cachedTokens: Int?
    public var sessionCostUsd: Double?
    public var ttftMs: Int?

    enum CodingKeys: String, CodingKey {
        case promptTokens = "prompt_tokens"
        case completionTokens = "completion_tokens"
        case cachedTokens = "cached_tokens"
        case sessionCostUsd = "session_cost_usd"
        case ttftMs = "ttft_ms"
    }

    public init(promptTokens: Int? = nil, completionTokens: Int? = nil, cachedTokens: Int? = nil, sessionCostUsd: Double? = nil, ttftMs: Int? = nil) {
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.cachedTokens = cachedTokens
        self.sessionCostUsd = sessionCostUsd
        self.ttftMs = ttftMs
    }
}

public enum TranscriptRole: String, Codable, Sendable {
    case user, assistant, tool, safety
}

public struct TranscriptPayload: Codable, Equatable, Sendable {
    public var entryId: String
    public var role: TranscriptRole
    public var text: String?
    public var toolSummary: String?
    public var telemetry: TelemetryPayload?

    enum CodingKeys: String, CodingKey {
        case entryId = "entry_id"
        case role, text
        case toolSummary = "tool_summary"
        case telemetry
    }
}

/// Union of all action argument keys across the action tool catalog (SPEC §5.2A).
public struct ActionArgs: Codable, Equatable, Sendable {
    public var x: Double?
    public var y: Double?
    public var elementId: String?
    public var button: String?
    public var clicks: Int?
    public var modifiers: [String]?
    public var fromX: Double?
    public var fromY: Double?
    public var toX: Double?
    public var toY: Double?
    public var durationMs: Int?
    public var dx: Double?
    public var dy: Double?
    public var text: String?
    public var submit: Bool?
    public var clearFirst: Bool?
    public var keys: [String]?
    public var `repeat`: Int?
    public var appName: String?
    public var ms: Int?
    public var reason: String?
    /// v1.3 `menu_select`: menu titles from the menu bar down, e.g. ["Insert", "Shape", "Oval"].
    public var path: [String]?
    /// v1.3 `menu_select`: an `mN` id from the latest `introspect.result` (menu_bar).
    public var menuId: String?
    /// v1.3 `ax_action`: press | show_menu | confirm | increment | decrement | set_value.
    public var action: String?
    /// v1.3 `ax_action` `set_value`.
    public var value: String?
    /// v1.3 `mouse_path`: [[x, y], …] in 0..1000 viewport coordinates.
    public var points: [[Double]]?

    enum CodingKeys: String, CodingKey {
        case x, y, button, clicks, modifiers, dx, dy, text, submit, keys, ms, reason, path, action, value, points
        case menuId = "menu_id"
        case elementId = "element_id"
        case fromX = "from_x"
        case fromY = "from_y"
        case toX = "to_x"
        case toY = "to_y"
        case durationMs = "duration_ms"
        case clearFirst = "clear_first"
        case `repeat`
        case appName = "app_name"
    }

    public init(
        x: Double? = nil, y: Double? = nil, elementId: String? = nil, button: String? = nil,
        clicks: Int? = nil, modifiers: [String]? = nil, fromX: Double? = nil, fromY: Double? = nil,
        toX: Double? = nil, toY: Double? = nil, durationMs: Int? = nil, dx: Double? = nil,
        dy: Double? = nil, text: String? = nil, submit: Bool? = nil, clearFirst: Bool? = nil,
        keys: [String]? = nil, repeat: Int? = nil, appName: String? = nil, ms: Int? = nil,
        reason: String? = nil, path: [String]? = nil, menuId: String? = nil, action: String? = nil,
        value: String? = nil, points: [[Double]]? = nil
    ) {
        self.x = x
        self.y = y
        self.elementId = elementId
        self.button = button
        self.clicks = clicks
        self.modifiers = modifiers
        self.fromX = fromX
        self.fromY = fromY
        self.toX = toX
        self.toY = toY
        self.durationMs = durationMs
        self.dx = dx
        self.dy = dy
        self.text = text
        self.submit = submit
        self.clearFirst = clearFirst
        self.keys = keys
        self.repeat = `repeat`
        self.appName = appName
        self.ms = ms
        self.reason = reason
        self.path = path
        self.menuId = menuId
        self.action = action
        self.value = value
        self.points = points
    }
}

public enum ActionTool: String, Codable, Sendable, CaseIterable {
    case mouseClick = "mouse_click"
    case mouseMove = "mouse_move"
    case mouseDrag = "mouse_drag"
    case scroll
    case typeText = "type_text"
    case keyPress = "key_press"
    case focusApp = "focus_app"
    case wait
    /// v1.3 `native_commands`.
    case menuSelect = "menu_select"
    case axAction = "ax_action"
    case mousePath = "mouse_path"

    /// Needs the `native_commands` capability.
    public var isNative: Bool { [.menuSelect, .axAction, .mousePath].contains(self) }
}

public struct ActionSpec: Codable, Equatable, Sendable {
    public var actionId: String
    public var tool: ActionTool
    public var args: ActionArgs

    enum CodingKeys: String, CodingKey {
        case actionId = "action_id"
        case tool, args
    }

    public init(actionId: String, tool: ActionTool, args: ActionArgs) {
        self.actionId = actionId
        self.tool = tool
        self.args = args
    }
}

public struct ActionExecutePayload: Codable, Equatable, Sendable {
    public static let maxActions = 8

    public var batchId: String
    public var speed: SpeedMode?
    public var stopOnUiChange: Bool?
    /// v1.1 `post_action_push` (§6.2).
    public var captureAfter: CaptureAfterSpec?
    public var actions: [ActionSpec]

    enum CodingKeys: String, CodingKey {
        case batchId = "batch_id"
        case speed
        case stopOnUiChange = "stop_on_ui_change"
        case captureAfter = "capture_after"
        case actions
    }

    public init(batchId: String, speed: SpeedMode?, stopOnUiChange: Bool?, actions: [ActionSpec], captureAfter: CaptureAfterSpec? = nil) {
        self.batchId = batchId
        self.speed = speed
        self.stopOnUiChange = stopOnUiChange
        self.captureAfter = captureAfter
        self.actions = actions
    }
}

public struct CancelBatchPayload: Codable, Equatable, Sendable {
    public var batchId: String?
    public var reason: String?

    enum CodingKeys: String, CodingKey {
        case batchId = "batch_id"
        case reason
    }
}

public struct OverlayAnnotationPayload: Codable, Equatable, Sendable {
    public var id: String
    public var kind: String
    public var ttlMs: Int?
    public var data: JSONValue

    enum CodingKeys: String, CodingKey {
        case id, kind, data
        case ttlMs = "ttl_ms"
    }

    public init(id: String, kind: String, ttlMs: Int?, data: JSONValue) {
        self.id = id
        self.kind = kind
        self.ttlMs = ttlMs
        self.data = data
    }
}

public struct OverlayCommandPayload: Codable, Equatable, Sendable {
    public var op: String
    public var ids: [String]?
    public var annotation: OverlayAnnotationPayload?

    public init(op: String, ids: [String]?, annotation: OverlayAnnotationPayload?) {
        self.op = op
        self.ids = ids
        self.annotation = annotation
    }
}

public enum RiskLevel: String, Codable, Sendable {
    case medium, high
}

public struct SafetyPromptPayload: Codable, Equatable, Sendable {
    public var requestId: String
    public var riskLevel: RiskLevel
    public var title: String
    public var description: String?
    public var actionSummary: String?
    public var anchorBounds: [Double]?
    public var countdownMs: Int?

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case riskLevel = "risk_level"
        case title, description
        case actionSummary = "action_summary"
        case anchorBounds = "anchor_bounds"
        case countdownMs = "countdown_ms"
    }
}

public struct ModelsStatusPayload: Codable, Equatable, Sendable {
    public var sttReady: Bool
    public var ttsReady: Bool
    public var vadReady: Bool
    public var downloading: Bool
    public var progress: Double?
    public var detail: String?

    enum CodingKeys: String, CodingKey {
        case sttReady = "stt_ready"
        case ttsReady = "tts_ready"
        case vadReady = "vad_ready"
        case downloading, progress, detail
    }

    public var allReady: Bool { sttReady && ttsReady && vadReady }
}
