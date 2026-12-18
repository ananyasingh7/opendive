// ABOUTME: macOS Keychain storage for the OpenRouter API key (com.opendive.openrouter) and the optional local Hermes
// ABOUTME: gateway key (com.opendive.hermes). Env fallbacks for CLI dev runs; secrets are never logged or put in defaults.

import Foundation
import Security

enum KeychainStore {
    static let service = "com.opendive.openrouter"
    static let account = "api_key"

    enum KeychainError: Error, LocalizedError {
        case unexpectedStatus(OSStatus)

        var errorDescription: String? {
            switch self {
            case .unexpectedStatus(let status):
                let message = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
                return "Keychain error: \(message)"
            }
        }
    }

    private static var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func loadAPIKey() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data, let key = String(data: data, encoding: .utf8), !key.isEmpty {
            return key
        }
        let env = ProcessInfo.processInfo.environment["OPENROUTER_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (env?.isEmpty == false) ? env : nil
    }

    static func saveAPIKey(_ key: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let data = Data(trimmed.utf8)
        let update: [String: Any] = [kSecValueData as String: data]
        var status = SecItemUpdate(baseQuery as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = baseQuery
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            add[kSecAttrLabel as String] = "OpenDive OpenRouter API key"
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
    }

    static func deleteAPIKey() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.unexpectedStatus(status) }
    }

    // MARK: Local Hermes gateway key (optional)

    /// Hermes' `API_SERVER_KEY` for the loopback Runs API. Same item shape as the OpenRouter key, separate service.
    static let hermesService = "com.opendive.hermes"

    private static var hermesQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: hermesService,
            kSecAttrAccount as String: account,
        ]
    }

    /// Keychain value, else `OPENDIVE_HERMES_API_KEY`, else nil.
    static func loadHermesAPIKey() -> String? {
        if let stored = storedHermesAPIKey() { return stored }
        let env = ProcessInfo.processInfo.environment["OPENDIVE_HERMES_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (env?.isEmpty == false) ? env : nil
    }

    /// Only the Keychain item (Settings shows "Saved in Keychain" vs "Not set").
    static func storedHermesAPIKey() -> String? {
        var query = hermesQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
              let key = String(data: data, encoding: .utf8), !key.isEmpty else { return nil }
        return key
    }

    static func saveHermesAPIKey(_ key: String) throws {
        let data = Data(key.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        var status = SecItemUpdate(hermesQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = hermesQuery
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            add[kSecAttrLabel as String] = "OpenDive local Hermes API key"
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
    }

    static func deleteHermesAPIKey() throws {
        let status = SecItemDelete(hermesQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.unexpectedStatus(status) }
    }

    /// Validates a key against OpenRouter's key endpoint (SPEC §7.1 "Keychain validation test ping").
    /// Returns round-trip latency in ms on success.
    static func verify(apiKey: String) async throws -> Int {
        var request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/key")!)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("OpenDive", forHTTPHeaderField: "X-Title")
        request.timeoutInterval = 10
        let start = Date()
        let (_, response) = try await URLSession.shared.data(for: request)
        let elapsed = Int(Date().timeIntervalSince(start) * 1000)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "OpenDive.Keychain", code: http.statusCode,
                          userInfo: [NSLocalizedDescriptionKey: http.statusCode == 401 ? "Key rejected by OpenRouter" : "OpenRouter returned \(http.statusCode)"])
        }
        return elapsed
    }
}
