// ABOUTME: What started, stopped or toggled a session — recorded in `session/start` and `session/stop` so an unexpected
// ABOUTME: start/stop (a shortcut shared with another app, a self-reopen) is attributable from the log alone.

import Foundation

public enum SessionTrigger: String, Sendable, CaseIterable {
    case hotkey, menu, orb, dock, text
    /// A reopen Apple event from something other than the Dock (`open -a`, another app, LaunchServices).
    case reopen
}

/// What to do with a reopen event (Dock click, `NSWorkspace.openApplication` on the running app).
public enum ReopenDecision: Equatable, Sendable {
    /// Sent by OpenDive itself (e.g. a `focus_app` aimed at itself): never toggle the session.
    case ignoreSelf
    case toggle(SessionTrigger)
}

public enum ReopenPolicy {
    public static let dockBundleId = "com.apple.dock"

    /// - Parameters: `senderPid` from the reopen Apple event (`keySenderPIDAttr`), nil when unknown.
    public static func decide(senderPid: Int32?, ownPid: Int32, senderBundleId: String?) -> ReopenDecision {
        if let senderPid, senderPid == ownPid { return .ignoreSelf }
        if senderBundleId?.lowercased() == dockBundleId { return .toggle(.dock) }
        // Unknown sender: still a deliberate user action most of the time (Dock without attribution, Finder double-click).
        return .toggle(senderPid == nil ? .dock : .reopen)
    }
}
