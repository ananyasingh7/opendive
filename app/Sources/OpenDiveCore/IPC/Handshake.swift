// ABOUTME: Daemon launch handshake (docs/IPC_CONTRACT.md §1): token generation, stdin line, OPENDIVE_READY parsing.
// ABOUTME: Also builds the exact `uv run` argv and the authenticated WebSocket request.

import Foundation
import Security

public struct ReadyInfo: Codable, Equatable, Sendable {
    public var host: String
    public var port: Int
    public var protocolVersion: Int
    /// v1.1 optional, additive (§1.3).
    public var capabilities: [String]?

    enum CodingKeys: String, CodingKey {
        case host, port, capabilities
        case protocolVersion = "protocol_version"
    }

    public init(host: String, port: Int, protocolVersion: Int, capabilities: [String]? = nil) {
        self.host = host
        self.port = port
        self.protocolVersion = protocolVersion
        self.capabilities = capabilities
    }
}

public enum HandshakeError: Error, Equatable {
    case notReadyLine
    case malformedJSON
    case nonLoopbackHost(String)
    case invalidPort(Int)
    case unsupportedProtocol(Int)
    case randomFailure(Int32)
}

public enum Handshake {
    public static let readyPrefix = "OPENDIVE_READY "
    public static let supportedProtocolVersion = 1

    /// 256-bit random token rendered as 64 lowercase hex chars.
    public static func generateToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else { throw HandshakeError.randomFailure(status) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// The single JSON line written to the daemon's stdin (newline-terminated).
    /// - Parameter hermesAPIKey: optional local Hermes gateway key (`Launch.hermes_api_key`). Omitted when empty, so a
    ///   daemon whose `Launch` predates the field (strict `extra="forbid"`) still accepts the line.
    public static func stdinLine(token: String, openRouterAPIKey: String?, hermesAPIKey: String? = nil) -> String {
        struct Line: Encodable {
            let token: String
            let openRouterAPIKey: String
            let hermesAPIKey: String?

            enum CodingKeys: String, CodingKey {
                case token
                case openRouterAPIKey = "openrouter_api_key"
                case hermesAPIKey = "hermes_api_key"
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let hermes = hermesAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        // Encoding plain strings cannot fail.
        let data = (try? encoder.encode(Line(token: token, openRouterAPIKey: openRouterAPIKey ?? "",
                                             hermesAPIKey: hermes?.isEmpty == false ? hermes : nil))) ?? Data()
        return String(decoding: data, as: UTF8.self) + "\n"
    }

    /// Returns nil for unrelated stdout lines; throws for a malformed or unsafe READY line.
    public static func parseReadyLine(_ rawLine: String) throws -> ReadyInfo? {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.hasPrefix(readyPrefix) else { return nil }
        let json = line.dropFirst(readyPrefix.count)
        guard let info = try? JSONDecoder().decode(ReadyInfo.self, from: Data(json.utf8)) else {
            throw HandshakeError.malformedJSON
        }
        guard info.host == "127.0.0.1" else { throw HandshakeError.nonLoopbackHost(info.host) }
        guard (1...65535).contains(info.port) else { throw HandshakeError.invalidPort(info.port) }
        guard info.protocolVersion == supportedProtocolVersion else {
            throw HandshakeError.unsupportedProtocol(info.protocolVersion)
        }
        return info
    }

    /// `uv run --project <daemonDir> opendive-daemon --port 0 --token-stdin`
    public static func daemonArguments(daemonDirectory: String) -> [String] {
        ["run", "--project", daemonDirectory, "opendive-daemon", "--port", "0", "--token-stdin"]
    }

    public static func webSocketURL(for info: ReadyInfo) -> URL {
        // Host is validated loopback and port is validated in range, so this cannot fail.
        URL(string: "ws://\(info.host):\(info.port)/ws")!
    }

    /// Upgrade request with bearer auth and no Origin header (contract §1.4).
    public static func webSocketRequest(for info: ReadyInfo, token: String) -> URLRequest {
        var request = URLRequest(url: webSocketURL(for: info))
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 10
        return request
    }
}
