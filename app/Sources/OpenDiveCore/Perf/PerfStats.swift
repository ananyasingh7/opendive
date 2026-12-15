// ABOUTME: Latency statistics (nearest-rank p50/p95, mean, min/max) and a fixed-width scoreboard table for `--perf-bench`.
// ABOUTME: Pure value types so the numbers the bench reports are unit-tested.

import Foundation

public struct PerfStats: Equatable, Sendable {
    public let count: Int
    public let mean: Double
    public let p50: Double
    public let p95: Double
    /// Nearest-rank p99 (with n=100 it is the second-largest sample; with smaller n it equals max).
    public let p99: Double
    public let min: Double
    public let max: Double

    public init(_ samples: [Double]) {
        let sorted = samples.sorted()
        count = sorted.count
        guard !sorted.isEmpty else {
            mean = 0; p50 = 0; p95 = 0; p99 = 0; min = 0; max = 0
            return
        }
        mean = sorted.reduce(0, +) / Double(sorted.count)
        p50 = Self.percentile(sorted, 0.50)
        p95 = Self.percentile(sorted, 0.95)
        p99 = Self.percentile(sorted, 0.99)
        min = sorted.first ?? 0
        max = sorted.last ?? 0
    }

    /// Nearest-rank percentile of already sorted samples.
    public static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let rank = Int((p * Double(sorted.count)).rounded(.up))
        return sorted[Swift.min(Swift.max(rank, 1), sorted.count) - 1]
    }

    public var json: JSONValue {
        ["n": .of(count), "mean": .of(mean), "p50": .of(p50), "p95": .of(p95), "p99": .of(p99), "min": .of(min), "max": .of(max)]
    }
}

/// One scoreboard line: a metric name, its stats and an optional free-form note (bytes, element count…).
public struct PerfRow: Sendable {
    public let section: String
    public let metric: String
    public let stats: PerfStats
    public let unit: String
    public let note: String

    public init(section: String, metric: String, stats: PerfStats, unit: String = "ms", note: String = "") {
        self.section = section
        self.metric = metric
        self.stats = stats
        self.unit = unit
        self.note = note
    }

    public var json: JSONValue {
        var object: [String: JSONValue] = ["section": .string(section), "metric": .string(metric), "unit": .string(unit),
                                           "stats": stats.json]
        if !note.isEmpty { object["note"] = .string(note) }
        return .object(object)
    }
}

public enum PerfTable {
    public static func render(_ rows: [PerfRow]) -> String {
        let metricWidth = Swift.max(6, rows.map(\.metric.count).max() ?? 0)
        func num(_ v: Double) -> String {
            let s = v >= 100 ? String(format: "%.0f", v) : String(format: "%.2f", v)
            return String(repeating: " ", count: Swift.max(0, 8 - s.count)) + s
        }
        func pad(_ s: String, _ w: Int) -> String { s + String(repeating: " ", count: Swift.max(0, w - s.count)) }
        var lines: [String] = []
        var section = ""
        for row in rows {
            if row.section != section {
                section = row.section
                lines.append("")
                lines.append("== \(section) ==")
                lines.append("\(pad("metric", metricWidth))      n     p50      p95     mean      max unit  note")
            }
            lines.append("\(pad(row.metric, metricWidth)) \(String(format: "%6d", row.stats.count)) \(num(row.stats.p50)) " +
                         "\(num(row.stats.p95)) \(num(row.stats.mean)) \(num(row.stats.max)) \(pad(row.unit, 4))  \(row.note)")
        }
        return lines.joined(separator: "\n")
    }
}
