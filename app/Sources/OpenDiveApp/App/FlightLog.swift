// ABOUTME: App-wide flight recorder instance (enabled by the "Full local debug logging" setting) plus geometry helpers
// ABOUTME: so every subsystem can record structured events with one call. See OpenDiveCore/Logging/FlightRecorder.

import CoreGraphics
import Foundation
import OpenDiveCore

extension FlightRecorder {
    /// Root from `OPENDIVE_LOG_DIR` or `~/.local/share/opendive/logs`. Off until SettingsStore applies the setting.
    static let app = FlightRecorder(rootDirectory: FlightRecorder.defaultRoot(), enabled: false)
}

/// `Flight.rec("action", "start", [...])` → `FlightRecorder.app`.
enum Flight {
    static func rec(_ category: String, _ event: String, _ data: [String: JSONValue] = [:]) {
        FlightRecorder.app.record(category, event, data)
    }

    static func rec<T: Encodable>(_ category: String, _ event: String, payload: T, extra: [String: JSONValue] = [:]) {
        FlightRecorder.app.record(category, event, payload: payload, extra: extra)
    }

    static var isOn: Bool { FlightRecorder.app.isEnabled }

    /// `[x, y, w, h]` in Quartz global points.
    static func rect(_ r: CGRect?) -> JSONValue {
        guard let r, !r.isNull else { return .null }
        return .array([r.minX, r.minY, r.width, r.height].map { .number(($0 * 10).rounded() / 10) })
    }

    static func point(_ p: CGPoint?) -> JSONValue {
        guard let p else { return .null }
        return .array([.number((p.x * 10).rounded() / 10), .number((p.y * 10).rounded() / 10)])
    }

    static func size(_ s: CGSize?) -> JSONValue {
        guard let s else { return .null }
        return .array([.number(s.width.rounded()), .number(s.height.rounded())])
    }
}
