// ABOUTME: IPC v1.3 payloads (docs/IPC_CONTRACT.md §6.2 / §6.4): `turn.outcome`, `introspect.request`, `introspect.result`.
// ABOUTME: Field names mirror daemon/src/opendive_daemon/protocol.py (TurnOutcome, IntrospectRequest, IntrospectResult).

import Foundation

extension MessageType {
    public static let turnOutcome = "turn.outcome"
    public static let introspectRequest = "introspect.request"
    public static let introspectResult = "introspect.result"
}

/// `turn.outcome` (daemon → app, `turn_outcomes`): sent once per user turn, just before the `state.changed` that ends it.
public struct TurnOutcomePayload: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable, CaseIterable {
        case completed, partial, blocked, failed, cancelled, interrupted
        case needsInput = "needs_input"
    }

    public var turnId: String
    /// Kept as a string so a status added later by the daemon still decodes (`statusValue` is nil then).
    public var status: String
    public var code: String
    public var message: String
    public var completed: [String]
    public var remaining: [String]
    public var retryable: Bool
    public var actions: Int
    public var elapsedMs: Int
    /// v1.4: router lane (`TurnRoute` raw value), the background job it spawned/steered, and who started the turn.
    public var route: String?
    public var jobId: String?
    public var source: String?

    enum CodingKeys: String, CodingKey {
        case turnId = "turn_id"
        case status, code, message, completed, remaining, retryable, actions, route, source
        case elapsedMs = "elapsed_ms"
        case jobId = "job_id"
    }

    public init(turnId: String, status: String, code: String, message: String, completed: [String] = [],
                remaining: [String] = [], retryable: Bool = false, actions: Int = 0, elapsedMs: Int = 0,
                route: String? = nil, jobId: String? = nil, source: String? = nil) {
        self.route = route
        self.jobId = jobId
        self.source = source
        self.turnId = turnId
        self.status = status
        self.code = code
        self.message = message
        self.completed = completed
        self.remaining = remaining
        self.retryable = retryable
        self.actions = actions
        self.elapsedMs = elapsedMs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        turnId = try c.decode(String.self, forKey: .turnId)
        status = try c.decode(String.self, forKey: .status)
        code = try c.decodeIfPresent(String.self, forKey: .code) ?? "ok"
        message = try c.decodeIfPresent(String.self, forKey: .message) ?? ""
        completed = try c.decodeIfPresent([String].self, forKey: .completed) ?? []
        remaining = try c.decodeIfPresent([String].self, forKey: .remaining) ?? []
        retryable = try c.decodeIfPresent(Bool.self, forKey: .retryable) ?? false
        actions = try c.decodeIfPresent(Int.self, forKey: .actions) ?? 0
        elapsedMs = try c.decodeIfPresent(Int.self, forKey: .elapsedMs) ?? 0
        route = try c.decodeIfPresent(String.self, forKey: .route)
        jobId = try c.decodeIfPresent(String.self, forKey: .jobId)
        source = try c.decodeIfPresent(String.self, forKey: .source)
    }

    public var statusValue: Status? { Status(rawValue: status) }
}

/// `introspect.request` (daemon → app, `app_introspection`).
public struct IntrospectRequestPayload: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case menuBar = "menu_bar"
        case axSubtree = "ax_subtree"
        case visualOcr = "visual_ocr"
    }

    public var requestId: String
    public var kind: Kind
    public var query: String?
    public var pathPrefix: [String]?
    public var elementId: String?
    public var roi: [Int]?
    public var depth: Int?
    public var allRoles: Bool?
    public var maxItems: Int?

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case kind, query, roi, depth
        case pathPrefix = "path_prefix"
        case elementId = "element_id"
        case allRoles = "all_roles"
        case maxItems = "max_items"
    }

    public init(requestId: String, kind: Kind, query: String? = nil, pathPrefix: [String]? = nil, elementId: String? = nil,
                roi: [Int]? = nil, depth: Int? = nil, allRoles: Bool? = nil, maxItems: Int? = nil) {
        self.requestId = requestId
        self.kind = kind
        self.query = query
        self.pathPrefix = pathPrefix
        self.elementId = elementId
        self.roi = roi
        self.depth = depth
        self.allRoles = allRoles
        self.maxItems = maxItems
    }

    /// AX subtree depth: default 5, capped at 6.
    public var clampedDepth: Int { min(max(depth ?? 5, 1), 6) }
    /// Items returned: default 40, 1…200.
    public var clampedMaxItems: Int { min(max(maxItems ?? 40, 1), 200) }
    /// A usable `[x1, y1, x2, y2]` ROI (clamped to 0..1000), nil for none / malformed / the whole frame.
    public var normalizedROI: NormalizedROI? { NormalizedROI(roi).flatMap { $0.isFull ? nil : $0 } }

    /// Hard per-kind time budget (seconds). Past it, the result is `partial` with what was gathered.
    public var budget: TimeInterval {
        switch kind {
        case .menuBar: return 0.25
        case .axSubtree: return 0.15
        case .visualOcr: return 0.4
        }
    }
}

/// `introspect.result` (app → daemon). `app` must equal the `frontmost_app` of the frame the daemon inspected.
public struct IntrospectResultPayload: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable { case ok, partial, error }

    public var requestId: String
    public var kind: IntrospectRequestPayload.Kind
    public var status: Status
    public var app: FrontmostAppInfo?
    public var complete: Bool
    public var elapsedMs: Double
    public var items: [JSONValue]
    public var error: String?

    enum CodingKeys: String, CodingKey {
        case requestId = "request_id"
        case kind, status, app, complete, items, error
        case elapsedMs = "elapsed_ms"
    }

    public init(requestId: String, kind: IntrospectRequestPayload.Kind, status: Status, app: FrontmostAppInfo?, complete: Bool,
                elapsedMs: Double, items: [JSONValue], error: String? = nil) {
        self.requestId = requestId
        self.kind = kind
        self.status = status
        self.app = app
        self.complete = complete
        self.elapsedMs = (elapsedMs * 10).rounded() / 10
        self.items = items
        self.error = error
    }

    public static func failure(_ request: IntrospectRequestPayload, app: FrontmostAppInfo?, elapsedMs: Double,
                               error: String) -> IntrospectResultPayload {
        IntrospectResultPayload(requestId: request.requestId, kind: request.kind, status: .error, app: app, complete: false,
                                elapsedMs: elapsedMs, items: [], error: error)
    }

    // `error` is always present (null when none), like the contract example.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(requestId, forKey: .requestId)
        try c.encode(kind, forKey: .kind)
        try c.encode(status, forKey: .status)
        try c.encodeIfPresent(app, forKey: .app)
        try c.encode(complete, forKey: .complete)
        try c.encode(elapsedMs, forKey: .elapsedMs)
        try c.encode(items, forKey: .items)
        try c.encode(error, forKey: .error)
    }
}
