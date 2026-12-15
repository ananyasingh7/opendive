// ABOUTME: Formats live token / cost telemetry for the transcript drawer footer (mockup `.drawer-foot`).
// ABOUTME: Merges partial telemetry updates so missing fields keep their last known value.

import Foundation

public struct TelemetrySnapshot: Equatable, Sendable {
    public var promptTokens: Int = 0
    public var completionTokens: Int = 0
    public var cachedTokens: Int = 0
    public var sessionCostUsd: Double = 0
    public var ttftMs: Int?

    public init() {}

    public mutating func merge(_ update: TelemetryPayload) {
        if let v = update.promptTokens { promptTokens = v }
        if let v = update.completionTokens { completionTokens = v }
        if let v = update.cachedTokens { cachedTokens = v }
        if let v = update.sessionCostUsd { sessionCostUsd = v }
        if let v = update.ttftMs { ttftMs = v }
    }

    public var cachedPercent: Int {
        guard promptTokens > 0 else { return 0 }
        return Int((Double(cachedTokens) / Double(promptTokens) * 100).rounded())
    }

    /// "Tokens: 1,420 in · 184 out (81% cached)"
    public var tokensLine: String {
        "Tokens: \(Self.grouped(promptTokens)) in · \(Self.grouped(completionTokens)) out (\(cachedPercent)% cached)"
    }

    /// "Est. $0.0004 · 340 ms TTFT"
    public var costLine: String {
        let cost = String(format: "Est. $%.4f", sessionCostUsd)
        guard let ttft = ttftMs else { return cost }
        return "\(cost) · \(ttft) ms TTFT"
    }

    private static func grouped(_ n: Int) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.groupingSeparator = ","
        f.usesGroupingSeparator = true
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: NSNumber(value: n)) ?? "\(n)"
    }
}
