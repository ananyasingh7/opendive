// ABOUTME: Typed overlay annotations decoded from `overlay.command` (contract §6.2) and a TTL-aware store.
// ABOUTME: Coordinates stay normalized (0..1000); the overlay view maps them to display-local points.

import CoreGraphics
import Foundation

public enum AnnotationColor: String, Codable, Sendable {
    case amber, blue, danger

    public init(loose: String?) {
        self = loose.flatMap { AnnotationColor(rawValue: $0.lowercased()) } ?? .amber
    }
}

public enum HighlightShape: String, Codable, Sendable {
    case box, circle, spotlight
}

public enum CalloutStyle: String, Codable, Sendable {
    case info, step, warning
}

public struct HighlightData: Codable, Equatable, Sendable {
    public var shape: HighlightShape
    public var bounds: [Double]
    public var color: String?
    public var label: String?
    public var pulse: Bool?
}

public struct ArrowData: Codable, Equatable, Sendable {
    public var from: [Double]
    public var to: [Double]
    public var color: String?
    public var label: String?
}

public struct CalloutData: Codable, Equatable, Sendable {
    public var pos: [Double]
    public var text: String
    public var style: CalloutStyle?
}

public struct DiagramNode: Codable, Equatable, Sendable {
    public var id: String
    public var label: String
    public var highlight: Bool?
}

public struct DiagramEdge: Codable, Equatable, Sendable {
    public var from: String
    public var to: String
    public var label: String?
}

public struct DiagramData: Codable, Equatable, Sendable {
    public var pos: [Double]
    public var title: String?
    public var nodes: [DiagramNode]
    public var edges: [DiagramEdge]?

    /// Nodes in flow order: follows edges from the first root, then appends any unvisited nodes.
    public var orderedNodes: [DiagramNode] {
        let edges = self.edges ?? []
        let byId = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let targets = Set(edges.map(\.to))
        var ordered: [DiagramNode] = []
        var seen = Set<String>()
        var cursor = nodes.first(where: { !targets.contains($0.id) })?.id ?? nodes.first?.id
        while let id = cursor, !seen.contains(id), let node = byId[id] {
            ordered.append(node)
            seen.insert(id)
            cursor = edges.first(where: { $0.from == id && !seen.contains($0.to) })?.to
        }
        for node in nodes where !seen.contains(node.id) {
            ordered.append(node)
            seen.insert(node.id)
        }
        return ordered
    }

    public func edgeLabel(from: String, to: String) -> String? {
        edges?.first(where: { $0.from == from && $0.to == to })?.label.flatMap { $0.isEmpty ? nil : $0 }
    }
}

public struct DrawStroke: Codable, Equatable, Sendable {
    public var points: [[Double]]
    public var color: String?
    public var width: Double?
}

public struct DrawData: Codable, Equatable, Sendable {
    public var strokes: [DrawStroke]
}

public enum AnnotationContent: Equatable, Sendable {
    case highlight(HighlightData)
    case arrow(ArrowData)
    case callout(CalloutData)
    case diagram(DiagramData)
    case draw(DrawData)
}

public struct Annotation: Identifiable, Equatable, Sendable {
    public var id: String
    public var content: AnnotationContent
    public var createdAt: TimeInterval
    /// Absolute expiry (monotonic seconds); nil means it persists until cleared.
    public var expiresAt: TimeInterval?

    public static func decode(_ payload: OverlayAnnotationPayload, now: TimeInterval) throws -> Annotation {
        let content: AnnotationContent
        switch payload.kind {
        case "highlight": content = .highlight(try payload.data.decode(as: HighlightData.self))
        case "arrow": content = .arrow(try payload.data.decode(as: ArrowData.self))
        case "callout": content = .callout(try payload.data.decode(as: CalloutData.self))
        case "diagram": content = .diagram(try payload.data.decode(as: DiagramData.self))
        case "draw": content = .draw(try payload.data.decode(as: DrawData.self))
        default: throw AnnotationError.unknownKind(payload.kind)
        }
        let ttl = payload.ttlMs.flatMap { $0 > 0 ? TimeInterval($0) / 1000 : nil }
        return Annotation(id: payload.id, content: content, createdAt: now, expiresAt: ttl.map { now + $0 })
    }
}

public enum AnnotationError: Error, Equatable {
    case unknownKind(String)
}

/// Ordered, id-keyed annotation set with TTL expiry. Value type; the UI layer owns the timer.
public struct AnnotationStore: Equatable, Sendable {
    public private(set) var items: [Annotation] = []

    public init() {}

    /// Adds or replaces (same id keeps its z-order position).
    public mutating func upsert(_ annotation: Annotation) {
        if let index = items.firstIndex(where: { $0.id == annotation.id }) {
            items[index] = annotation
        } else {
            items.append(annotation)
        }
    }

    /// Empty `ids` clears everything (contract: `clear_annotations` with empty ids = clear all).
    public mutating func clear(ids: [String]) {
        if ids.isEmpty {
            items.removeAll()
        } else {
            let doomed = Set(ids)
            items.removeAll { doomed.contains($0.id) }
        }
    }

    /// Removes expired annotations; returns the removed ids.
    @discardableResult
    public mutating func expire(now: TimeInterval) -> [String] {
        let expired = items.filter { ($0.expiresAt ?? .infinity) <= now }.map(\.id)
        if !expired.isEmpty {
            items.removeAll { ($0.expiresAt ?? .infinity) <= now }
        }
        return expired
    }

    public var nextExpiry: TimeInterval? {
        items.compactMap(\.expiresAt).min()
    }

    public var hasSpotlight: Bool {
        items.contains {
            if case .highlight(let h) = $0.content { return h.shape == .spotlight }
            return false
        }
    }
}

/// Catmull-Rom spline sampling for smooth freehand strokes (SPEC §5.2B `annotate_draw`).
public enum CatmullRom {
    /// Returns a dense polyline passing through every control point.
    public static func interpolate(_ points: [CGPoint], segmentsPerSpan: Int = 8) -> [CGPoint] {
        guard points.count > 2, segmentsPerSpan > 0 else { return points }
        var out: [CGPoint] = [points[0]]
        for i in 0..<(points.count - 1) {
            let p0 = points[max(i - 1, 0)]
            let p1 = points[i]
            let p2 = points[i + 1]
            let p3 = points[min(i + 2, points.count - 1)]
            for step in 1...segmentsPerSpan {
                let t = CGFloat(step) / CGFloat(segmentsPerSpan)
                let t2 = t * t
                let t3 = t2 * t
                let x = 0.5 * ((2 * p1.x) + (-p0.x + p2.x) * t + (2 * p0.x - 5 * p1.x + 4 * p2.x - p3.x) * t2 + (-p0.x + 3 * p1.x - 3 * p2.x + p3.x) * t3)
                let y = 0.5 * ((2 * p1.y) + (-p0.y + p2.y) * t + (2 * p0.y - 5 * p1.y + 4 * p2.y - p3.y) * t2 + (-p0.y + 3 * p1.y - 3 * p2.y + p3.y) * t3)
                out.append(CGPoint(x: x, y: y))
            }
        }
        return out
    }
}
