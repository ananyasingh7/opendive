// ABOUTME: One-line, privacy-conscious summaries of action.execute batches for the unified log, plus a fallback
// ABOUTME: action.result for payloads that fail to decode (so the daemon never waits out its 60 s timeout).

import Foundation

public enum ActionLogFormatter {
    /// e.g. `focus_app(app_name=Calendar) · key_press(keys=cmd+n) · type_text(len=24, submit)`.
    /// Typed text is summarised by length only: it can be sensitive.
    public static func summary(_ payload: ActionExecutePayload) -> String {
        payload.actions.map(summary).joined(separator: " · ")
    }

    public static func summary(_ action: ActionSpec) -> String {
        let a = action.args
        var parts: [String] = []
        func coord(_ x: Double?, _ y: Double?, _ label: String = "") {
            if let x, let y { parts.append("\(label)(\(Int(x)),\(Int(y)))") }
        }
        if let id = a.elementId { parts.append("element_id=\(id)") }
        coord(a.x, a.y)
        coord(a.fromX, a.fromY, "from")
        coord(a.toX, a.toY, "to")
        if let button = a.button, button != "left" { parts.append("button=\(button)") }
        if let clicks = a.clicks, clicks > 1 { parts.append("clicks=\(clicks)") }
        if let mods = a.modifiers, !mods.isEmpty { parts.append("mods=\(mods.joined(separator: "+"))") }
        if a.dx != nil || a.dy != nil { parts.append("dx=\(Int(a.dx ?? 0)),dy=\(Int(a.dy ?? 0))") }
        if let text = a.text { parts.append("len=\(text.count)" + (a.submit == true ? ", submit" : "")) }
        if let keys = a.keys { parts.append("keys=\(keys.joined(separator: "+"))" + ((a.repeat ?? 1) > 1 ? "×\(a.repeat!)" : "")) }
        if let app = a.appName { parts.append("app_name=\(app)") }
        if let ms = a.ms { parts.append("ms=\(ms)") }
        if let path = a.path { parts.append("path=\(path.joined(separator: " > "))") }
        if let id = a.menuId { parts.append("menu_id=\(id)") }
        if let action = a.action { parts.append("action=\(action)") }
        if a.value != nil { parts.append("value=<\(a.value?.count ?? 0) chars>") }
        if let points = a.points { parts.append("points=\(points.count)") }
        return "\(action.tool.rawValue)(\(parts.joined(separator: ", ")))"
    }

    /// Best-effort error result when `action.execute` cannot be decoded (e.g. a tool this build does not know).
    /// Returns nil if not even the batch/action ids can be recovered.
    public static func undecodableResult(rawEnvelope: String, error: Error) -> ActionResultPayload? {
        guard let data = rawEnvelope.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["payload"] as? [String: Any],
              let batchId = payload["batch_id"] as? String else { return nil }
        let first = (payload["actions"] as? [[String: Any]])?.first
        let actionId = first?["action_id"] as? String ?? batchId
        let tool = first?["tool"] as? String ?? "?"
        return ActionResultPayload(actionId: actionId, batchId: batchId, status: .error, completedCount: 0, elapsedMs: 0,
                                   error: "app could not decode action.execute (first tool: \(tool)): \(error)")
    }
}
