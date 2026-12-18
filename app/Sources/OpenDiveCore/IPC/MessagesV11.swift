// ABOUTME: IPC v1.1 additive types (docs/IPC_CONTRACT.md §1, §6.1–6.3): capabilities, capture_after, frame timing,
// ABOUTME: ROI geometry, and the bounded reactive reflex messages (reactive.start/cancel/event/ended).

import CoreGraphics
import Foundation

public enum Capability {
    public static let postActionPush = "post_action_push"
    public static let roiCapture = "roi_capture"
    public static let frameTiming = "frame_timing"
    public static let reactiveReflex = "reactive_reflex"
    /// v1.3: `turn.outcome` at the end of every turn.
    public static let turnOutcomes = "turn_outcomes"
    /// v1.3: read-only `introspect.request` → `introspect.result` (menu bar, AX subtree, OCR).
    public static let appIntrospection = "app_introspection"
    /// v1.3: `menu_select`, `ax_action`, `mouse_path` in `action.execute`.
    public static let nativeCommands = "native_commands"
    /// Everything this app implements, advertised in `session.start`.
    public static let all = [postActionPush, roiCapture, frameTiming, reactiveReflex, turnOutcomes, appIntrospection, nativeCommands]
}

/// `action.execute.capture_after` (§6.2).
public struct CaptureAfterSpec: Codable, Equatable, Sendable {
    public var observationId: String?
    public var maxEdge: Int?
    public var quality: Int?
    public var includeAx: Bool?
    public var settleMsMax: Int?

    enum CodingKeys: String, CodingKey {
        case observationId = "observation_id"
        case maxEdge = "max_edge"
        case quality
        case includeAx = "include_ax"
        case settleMsMax = "settle_ms_max"
    }

    public init(observationId: String?, maxEdge: Int?, quality: Int?, includeAx: Bool?, settleMsMax: Int?) {
        self.observationId = observationId
        self.maxEdge = maxEdge
        self.quality = quality
        self.includeAx = includeAx
        self.settleMsMax = settleMsMax
    }

    /// Cap applied by the app: 0..1000 ms, default 120.
    public var settleCap: TimeInterval { TimeInterval(min(max(settleMsMax ?? 120, 0), 1000)) / 1000 }
}

/// `perception.frame_meta.timing` (§6.1). Times are milliseconds on the host monotonic clock.
public struct FrameTiming: Codable, Equatable, Sendable {
    public var capturedAtMs: Double
    public var frameAgeMs: Double
    public var composeMs: Double
    public var axMs: Double
    public var bytes: Int

    enum CodingKeys: String, CodingKey {
        case capturedAtMs = "captured_at_ms"
        case frameAgeMs = "frame_age_ms"
        case composeMs = "compose_ms"
        case axMs = "ax_ms"
        case bytes
    }

    public init(capturedAtMs: Double, frameAgeMs: Double, composeMs: Double, axMs: Double, bytes: Int) {
        func r(_ v: Double) -> Double { (v * 10).rounded() / 10 }
        self.capturedAtMs = r(capturedAtMs)
        self.frameAgeMs = r(frameAgeMs)
        self.composeMs = r(composeMs)
        self.axMs = r(axMs)
        self.bytes = bytes
    }
}

/// `[x1, y1, x2, y2]` in viewport 0..1000 (§6.2 `roi`).
public struct NormalizedROI: Equatable, Sendable {
    public let x1: Int, y1: Int, x2: Int, y2: Int

    /// Clamps to 0..1000 and orders corners; nil when malformed or smaller than 1 unit on either axis.
    public init?(_ values: [Int]?) {
        guard let values, values.count == 4 else { return nil }
        let c = values.map { min(max($0, 0), 1000) }
        let (a, b, cc, d) = (min(c[0], c[2]), min(c[1], c[3]), max(c[0], c[2]), max(c[1], c[3]))
        guard cc - a >= 1, d - b >= 1 else { return nil }
        x1 = a; y1 = b; x2 = cc; y2 = d
    }

    public var array: [Int] { [x1, y1, x2, y2] }
    public var isFull: Bool { x1 == 0 && y1 == 0 && x2 == 1000 && y2 == 1000 }

    /// Quartz global rect of this ROI inside `viewport`.
    public func globalRect(in viewport: CGRect) -> CGRect {
        CGRect(x: viewport.minX + viewport.width * CGFloat(x1) / 1000,
               y: viewport.minY + viewport.height * CGFloat(y1) / 1000,
               width: viewport.width * CGFloat(x2 - x1) / 1000,
               height: viewport.height * CGFloat(y2 - y1) / 1000)
    }

    /// Contract mapping of an ROI-image coordinate back to viewport 0..1000: `x = round(x1 + nx * (x2 - x1) / 1000)`.
    public func toViewport(nx: Double, ny: Double) -> (x: Int, y: Int) {
        (Int((Double(x1) + nx * Double(x2 - x1) / 1000).rounded()), Int((Double(y1) + ny * Double(y2 - y1) / 1000).rounded()))
    }
}

// MARK: - Reactive reflex (§6.3)

public enum ReactiveMode: String, Codable, Sendable, CaseIterable {
    case colorBlob = "color_blob"
    case diffCentroid = "diff_centroid"
    case templateMatch = "template_match"
    case textMatch = "text_match"
    case axAppear = "ax_appear"
}

public struct ReactiveSignature: Codable, Equatable, Sendable {
    public var rgb: [Int]?
    public var tolerance: Int?
    public var minAreaPx: Int?
    public var maxAreaPx: Int?
    public var templateRoi: [Int]?
    public var text: String?
    public var axRole: String?
    public var axLabel: String?
    public var diffThreshold: Int?

    enum CodingKeys: String, CodingKey {
        case rgb, tolerance, text
        case minAreaPx = "min_area_px"
        case maxAreaPx = "max_area_px"
        case templateRoi = "template_roi"
        case axRole = "ax_role"
        case axLabel = "ax_label"
        case diffThreshold = "diff_threshold"
    }

    public init(rgb: [Int]? = nil, tolerance: Int? = nil, minAreaPx: Int? = nil, maxAreaPx: Int? = nil, templateRoi: [Int]? = nil,
                text: String? = nil, axRole: String? = nil, axLabel: String? = nil, diffThreshold: Int? = nil) {
        self.rgb = rgb
        self.tolerance = tolerance
        self.minAreaPx = minAreaPx
        self.maxAreaPx = maxAreaPx
        self.templateRoi = templateRoi
        self.text = text
        self.axRole = axRole
        self.axLabel = axLabel
        self.diffThreshold = diffThreshold
    }
}

public struct ReactiveActionSpec: Codable, Equatable, Sendable {
    public var tool: ActionTool
    public var button: String?
    public var keys: [String]?
    public var offsetX: Double?
    public var offsetY: Double?

    enum CodingKeys: String, CodingKey {
        case tool, button, keys
        case offsetX = "offset_x"
        case offsetY = "offset_y"
    }

    public init(tool: ActionTool, button: String? = nil, keys: [String]? = nil, offsetX: Double? = nil, offsetY: Double? = nil) {
        self.tool = tool
        self.button = button
        self.keys = keys
        self.offsetX = offsetX
        self.offsetY = offsetY
    }
}

public struct ReactiveStopOn: Codable, Equatable, Sendable {
    public var signatureAbsentMs: Int?
    public var count: Int?

    enum CodingKeys: String, CodingKey {
        case signatureAbsentMs = "signature_absent_ms"
        case count
    }

    public init(signatureAbsentMs: Int? = nil, count: Int? = nil) {
        self.signatureAbsentMs = signatureAbsentMs
        self.count = count
    }
}

public struct ReactiveStartPayload: Codable, Equatable, Sendable {
    public var reactiveId: String
    public var basisFrameId: String?
    public var displayId: UInt32?
    public var roi: [Int]?
    public var mode: ReactiveMode
    public var signature: ReactiveSignature?
    public var action: ReactiveActionSpec
    public var cooldownMs: Int?
    public var stableFrames: Int?
    public var maxActions: Int?
    public var maxCpm: Int?
    public var timeoutMs: Int?
    public var stopOn: ReactiveStopOn?

    enum CodingKeys: String, CodingKey {
        case reactiveId = "reactive_id"
        case basisFrameId = "basis_frame_id"
        case displayId = "display_id"
        case roi, mode, signature, action
        case cooldownMs = "cooldown_ms"
        case stableFrames = "stable_frames"
        case maxActions = "max_actions"
        case maxCpm = "max_cpm"
        case timeoutMs = "timeout_ms"
        case stopOn = "stop_on"
    }

    public init(reactiveId: String, basisFrameId: String? = nil, displayId: UInt32? = nil, roi: [Int]? = nil, mode: ReactiveMode,
                signature: ReactiveSignature? = nil, action: ReactiveActionSpec, cooldownMs: Int? = nil, stableFrames: Int? = nil,
                maxActions: Int? = nil, maxCpm: Int? = nil, timeoutMs: Int? = nil, stopOn: ReactiveStopOn? = nil) {
        self.reactiveId = reactiveId
        self.basisFrameId = basisFrameId
        self.displayId = displayId
        self.roi = roi
        self.mode = mode
        self.signature = signature
        self.action = action
        self.cooldownMs = cooldownMs
        self.stableFrames = stableFrames
        self.maxActions = maxActions
        self.maxCpm = maxCpm
        self.timeoutMs = timeoutMs
        self.stopOn = stopOn
    }
}

public struct ReactiveCancelPayload: Codable, Equatable, Sendable {
    public var reactiveId: String?
    public var reason: String?

    enum CodingKeys: String, CodingKey {
        case reactiveId = "reactive_id"
        case reason
    }

    public init(reactiveId: String?, reason: String?) {
        self.reactiveId = reactiveId
        self.reason = reason
    }
}

public struct ReactiveEventPayload: Codable, Equatable, Sendable {
    public var reactiveId: String
    public var actions: Int
    public var lastReactionMs: Double?
    public var staleRejected: Int

    enum CodingKeys: String, CodingKey {
        case reactiveId = "reactive_id"
        case actions
        case lastReactionMs = "last_reaction_ms"
        case staleRejected = "stale_rejected"
    }

    public init(reactiveId: String, actions: Int, lastReactionMs: Double?, staleRejected: Int) {
        self.reactiveId = reactiveId
        self.actions = actions
        self.lastReactionMs = lastReactionMs.map { ($0 * 10).rounded() / 10 }
        self.staleRejected = staleRejected
    }
}

public enum ReactiveEndReason: String, Codable, Sendable {
    case done
    case countReached = "count_reached"
    case absentTimeout = "absent_timeout"
    case timeout
    case userOverride = "user_override"
    case escEsc = "esc_esc"
    case sessionStop = "session_stop"
    case windowChanged = "window_changed"
    case redacted
    case blockedGuideMode = "blocked_guide_mode"
    case cancelled
    case error

    /// §6.3: a verification frame (`trigger: "reactive_end"`) follows unless the user took over or the session stopped.
    public var wantsVerificationFrame: Bool { self != .userOverride && self != .escEsc && self != .sessionStop }
}

public struct ReactiveEndedPayload: Codable, Equatable, Sendable {
    public var reactiveId: String
    public var reason: ReactiveEndReason
    public var actions: Int
    public var misses: Int
    public var staleRejected: Int
    public var elapsedMs: Double
    public var clicksPerMin: Double
    public var reactionMeanMs: Double?
    public var reactionP50Ms: Double?
    public var reactionP95Ms: Double?
    public var error: String?

    enum CodingKeys: String, CodingKey {
        case reactiveId = "reactive_id"
        case reason, actions, misses, error
        case staleRejected = "stale_rejected"
        case elapsedMs = "elapsed_ms"
        case clicksPerMin = "clicks_per_min"
        case reactionMeanMs = "reaction_mean_ms"
        case reactionP50Ms = "reaction_p50_ms"
        case reactionP95Ms = "reaction_p95_ms"
    }

    public init(reactiveId: String, reason: ReactiveEndReason, actions: Int, misses: Int, staleRejected: Int, elapsedMs: Double,
                clicksPerMin: Double, reactionMeanMs: Double?, reactionP50Ms: Double?, reactionP95Ms: Double?, error: String?) {
        func r(_ v: Double) -> Double { (v * 10).rounded() / 10 }
        self.reactiveId = reactiveId
        self.reason = reason
        self.actions = actions
        self.misses = misses
        self.staleRejected = staleRejected
        self.elapsedMs = r(elapsedMs)
        self.clicksPerMin = r(clicksPerMin)
        self.reactionMeanMs = reactionMeanMs.map(r)
        self.reactionP50Ms = reactionP50Ms.map(r)
        self.reactionP95Ms = reactionP95Ms.map(r)
        self.error = error
    }

    /// `error` is always present on the wire (null when none), like `action.result`.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(reactiveId, forKey: .reactiveId)
        try c.encode(reason, forKey: .reason)
        try c.encode(actions, forKey: .actions)
        try c.encode(misses, forKey: .misses)
        try c.encode(staleRejected, forKey: .staleRejected)
        try c.encode(elapsedMs, forKey: .elapsedMs)
        try c.encode(clicksPerMin, forKey: .clicksPerMin)
        try c.encodeIfPresent(reactionMeanMs, forKey: .reactionMeanMs)
        try c.encodeIfPresent(reactionP50Ms, forKey: .reactionP50Ms)
        try c.encodeIfPresent(reactionP95Ms, forKey: .reactionP95Ms)
        try c.encode(error, forKey: .error)
    }
}
