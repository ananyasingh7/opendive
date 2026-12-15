// ABOUTME: Local flight recorder: non-blocking structured JSONL event log under ~/.local/share/opendive/logs/app/
// ABOUTME: (0700 dirs, 0600 files, latest-app.jsonl symlink, keep newest N files). Secrets are redacted before writing.

import Foundation

public final class FlightRecorder: @unchecked Sendable {
    public static let defaultKeepFiles = 25
    /// Events waiting to be written beyond this are dropped (and counted) so callers never block or grow memory.
    public static let maxBacklog = 20_000
    public static let redacted = "<redacted>"
    /// Keys whose values are never written, at any depth (compared case-insensitively).
    public static let secretKeys: Set<String> = [
        "openrouter_api_key", "openrouterapikey", "api_key", "apikey", "token", "bearer", "authorization", "password",
    ]
    public static let latestLinkName = "latest-app.jsonl"

    /// `OPENDIVE_LOG_DIR` if set, else `~/.local/share/opendive/logs`.
    public static func defaultRoot(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let custom = environment["OPENDIVE_LOG_DIR"], !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/opendive/logs", isDirectory: true)
    }

    public let rootDirectory: URL
    public var appDirectory: URL { rootDirectory.appendingPathComponent("app", isDirectory: true) }
    public var latestLink: URL { rootDirectory.appendingPathComponent(Self.latestLinkName) }

    private let keepFiles: Int
    private let pid: Int32
    private let startedAt: Date
    private let queue = DispatchQueue(label: "com.opendive.flight-recorder", qos: .utility)
    private let lock = NSLock()
    private var enabled: Bool
    private var backlog = 0
    private var dropped = 0
    private var seq = 0
    // Queue-confined.
    private var handle: FileHandle?
    private var currentFile: URL?
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()
    private static let timestampFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    public init(rootDirectory: URL, keepFiles: Int = FlightRecorder.defaultKeepFiles, enabled: Bool = true,
                pid: Int32 = ProcessInfo.processInfo.processIdentifier, startedAt: Date = Date()) {
        self.rootDirectory = rootDirectory
        self.keepFiles = max(1, keepFiles)
        self.enabled = enabled
        self.pid = pid
        self.startedAt = startedAt
    }

    deinit {
        try? handle?.close()
    }

    // MARK: Control

    public var isEnabled: Bool {
        get { lock.withLock { enabled } }
        set { lock.withLock { enabled = newValue } }
    }

    /// Events dropped because the writer fell behind (also reported in the log when it catches up).
    public var droppedCount: Int { lock.withLock { dropped } }

    /// The file this process writes to (nil until the first event is written).
    public var currentFileURL: URL? { queue.sync { currentFile } }

    /// Waits until everything recorded so far is on disk (tests, quit).
    public func flush() {
        queue.sync { try? handle?.synchronize() }
    }

    // MARK: Recording

    /// Records `{ts, seq, cat, event, data}`. Cheap on the caller: the line is redacted, encoded and written on the
    /// recorder's own queue. A no-op while disabled.
    public func record(_ category: String, _ event: String, _ data: [String: JSONValue] = [:]) {
        let now = Date()
        let admitted: (seq: Int, droppedBefore: Int)? = lock.withLock {
            guard enabled else { return nil }
            guard backlog < Self.maxBacklog else {
                dropped += 1
                return nil
            }
            backlog += 1
            seq += 1
            let reportDrops = dropped
            dropped = 0
            return (seq, reportDrops)
        }
        guard let admitted else { return }
        queue.async { [self] in
            defer { lock.withLock { backlog -= 1 } }
            var object: [String: JSONValue] = [
                "ts": .string(Self.timestampFormatter.string(from: now)),
                "uptime_s": .number((now.timeIntervalSince(startedAt) * 1000).rounded() / 1000),
                "seq": .number(Double(admitted.seq)),
                "cat": .string(category),
                "event": .string(event),
            ]
            if !data.isEmpty { object["data"] = Self.redact(.object(data)) }
            if admitted.droppedBefore > 0 { object["dropped_before"] = .number(Double(admitted.droppedBefore)) }
            write(.object(object))
        }
    }

    /// Records an Encodable payload (e.g. an IPC envelope or `ActionExecutePayload`) under `data.payload`, plus `extra`.
    public func record<T: Encodable>(_ category: String, _ event: String, payload: T, extra: [String: JSONValue] = [:]) {
        guard isEnabled else { return }
        var data = extra
        data["payload"] = Self.jsonValue(payload)
        record(category, event, data)
    }

    // MARK: Folder management

    /// Total bytes of regular files under the logs root (app + daemon logs, frames, audio).
    public func directorySize() -> Int64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        guard let walker = FileManager.default.enumerator(at: rootDirectory, includingPropertiesForKeys: keys) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in walker {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileSize ?? 0)
        }
        return total
    }

    /// Deletes everything under the logs root and starts a fresh app log file for this process.
    public func clear() {
        queue.sync {
            try? handle?.close()
            handle = nil
            currentFile = nil
            let fm = FileManager.default
            for url in (try? fm.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: nil)) ?? [] {
                try? fm.removeItem(at: url)
            }
        }
        record("recorder", "cleared")
    }

    /// Deletes the oldest `*.jsonl` files in `directory` so at most `keep` remain (names sort chronologically).
    @discardableResult
    public static func prune(directory: URL, keep: Int) -> [URL] {
        let fm = FileManager.default
        let files = ((try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "jsonl" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard files.count > keep else { return [] }
        let doomed = Array(files.prefix(files.count - keep))
        for url in doomed { try? fm.removeItem(at: url) }
        return doomed
    }

    // MARK: Redaction / encoding

    public static func redact(_ value: JSONValue) -> JSONValue {
        switch value {
        case .object(let fields):
            var out: [String: JSONValue] = [:]
            for (key, inner) in fields {
                out[key] = secretKeys.contains(key.lowercased()) && inner != .null ? .string(redacted) : redact(inner)
            }
            return .object(out)
        case .array(let items):
            return .array(items.map(redact))
        default:
            return value
        }
    }

    public static func jsonValue<T: Encodable>(_ value: T) -> JSONValue {
        guard let data = try? JSONEncoder().encode(value),
              let decoded = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return .string(String(describing: value))
        }
        return decoded
    }

    // MARK: Writing (queue-confined)

    private func write(_ line: JSONValue) {
        guard let handle = openIfNeeded(), var bytes = try? encoder.encode(line) else { return }
        bytes.append(0x0A)
        try? handle.write(contentsOf: bytes)
    }

    private func openIfNeeded() -> FileHandle? {
        if let handle { return handle }
        let fm = FileManager.default
        let dirAttributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        do {
            try fm.createDirectory(at: rootDirectory, withIntermediateDirectories: true, attributes: dirAttributes)
            try fm.createDirectory(at: appDirectory, withIntermediateDirectories: true, attributes: dirAttributes)
            try? fm.setAttributes(dirAttributes, ofItemAtPath: rootDirectory.path)
            try? fm.setAttributes(dirAttributes, ofItemAtPath: appDirectory.path)
        } catch {
            return nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        var name = "\(formatter.string(from: startedAt))_pid\(pid).jsonl"
        if currentFile == nil, fm.fileExists(atPath: appDirectory.appendingPathComponent(name).path) {
            name = "\(formatter.string(from: Date()))_pid\(pid)_\(Int(Date().timeIntervalSince1970 * 1000) % 1000).jsonl"
        }
        let url = appDirectory.appendingPathComponent(name)
        if !fm.fileExists(atPath: url.path) {
            guard fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return nil }
        }
        guard let opened = try? FileHandle(forWritingTo: url) else { return nil }
        _ = try? opened.seekToEnd()
        handle = opened
        currentFile = url
        Self.prune(directory: appDirectory, keep: keepFiles)
        // latest-app.jsonl → app/<file> (relative, so the folder can be moved/copied for a bug report).
        try? fm.removeItem(at: latestLink)
        try? fm.createSymbolicLink(atPath: latestLink.path, withDestinationPath: "app/\(name)")
        return opened
    }
}

// MARK: Literal sugar for event fields: `["count": 3, "name": "x", "ok": true]`.

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
    public init(nilLiteral: ()) { self = .null }
}

public extension JSONValue {
    static func of(_ value: String?) -> JSONValue { value.map(JSONValue.string) ?? .null }
    static func of(_ value: Bool?) -> JSONValue { value.map(JSONValue.bool) ?? .null }
    static func of<N: BinaryInteger>(_ value: N?) -> JSONValue { value.map { .number(Double($0)) } ?? .null }
    static func of<N: BinaryFloatingPoint>(_ value: N?) -> JSONValue {
        value.map { .number((Double($0) * 1000).rounded() / 1000) } ?? .null
    }
    static func of(_ values: [String]) -> JSONValue { .array(values.map(JSONValue.string)) }
}
