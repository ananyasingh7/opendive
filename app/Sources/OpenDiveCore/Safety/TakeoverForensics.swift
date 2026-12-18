// ABOUTME: Diagnostic record attached to a takeover / Esc×2 decision: tag, event source, the synthetic glide in flight and
// ABOUTME: how far the event was from it — to tell a phantom takeover (our own move) from a real hand. Logging only.

import CoreGraphics
import Foundation

/// The glide/drag OpenDive is posting right now (Quartz global), and when it started (system uptime, seconds).
public struct SyntheticPath: Equatable, Sendable {
    public var from: CGPoint
    public var to: CGPoint
    public var startedAt: TimeInterval

    public init(from: CGPoint, to: CGPoint, startedAt: TimeInterval) {
        self.from = from
        self.to = to
        self.startedAt = startedAt
    }
}

public enum TakeoverForensics {
    /// Shortest distance from `p` to the segment a→b.
    public static func distance(from p: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let length2 = dx * dx + dy * dy
        guard length2 > 0 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / length2))
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    /// `CGEventSourceStateID` raw value → name (combined session = what OpenDive posts with; HID = hardware).
    public static func sourceStateName(_ raw: Int64) -> String {
        switch raw {
        case 0: return "combined_session"
        case 1: return "hid_system"
        case -1: return "private"
        default: return "unknown(\(raw))"
        }
    }

    public static func record(location: CGPoint, userData: Int64, sourcePid: Int64, ownPid: Int32, sourceStateId: Int64,
                              delta: CGVector, anchor: CGPoint?, path: SyntheticPath?, lastSyntheticAt: TimeInterval?,
                              now: TimeInterval) -> [String: JSONValue] {
        func point(_ p: CGPoint) -> JSONValue { .array([.number(round1(p.x)), .number(round1(p.y))]) }
        var out: [String: JSONValue] = [
            "magic_tag": .bool(SyntheticEventTag.isSynthetic(userData: userData)),
            "user_data": userData == 0 ? .null : .string(String(format: "0x%llX", userData)),
            "event_source_state": .string(sourceStateName(sourceStateId)),
            "source_pid": .number(Double(sourcePid)),
            "source_is_self": .bool(sourcePid == Int64(ownPid)),
            "delta": .array([.number(Double(delta.dx)), .number(Double(delta.dy))]),
            "anchor": anchor.map(point) ?? .null,
            "distance_from_anchor": anchor.map { .number(round1(hypot(location.x - $0.x, location.y - $0.y))) } ?? .null,
            "ms_since_synthetic": lastSyntheticAt.map { .number(round1((now - $0) * 1000)) } ?? .null,
        ]
        if let path {
            out["active_synthetic_path"] = .object(["from": point(path.from), "to": point(path.to),
                                                     "age_ms": .number(round1((now - path.startedAt) * 1000))])
            out["distance_from_path"] = .number(round1(distance(from: location, toSegment: path.from, path.to)))
        } else {
            out["active_synthetic_path"] = .null
            out["distance_from_path"] = .null
        }
        return out
    }

    private static func round1(_ v: CGFloat) -> Double { (Double(v) * 10).rounded() / 10 }
    private static func round1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
}
