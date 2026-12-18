// ABOUTME: Refuses `focus_app` aimed at OpenDive itself. Opening our own running bundle makes AppKit deliver a reopen
// ABOUTME: event, which toggles the session off (round 2 `freeform-clock`: session stopped 23 ms after focus_app("OpenDive")).

import Foundation

public enum SelfFocusPolicy {
    public static let refusal = "Refused: cannot focus OpenDive itself; focus the target app instead"
    /// Names and ids that mean "OpenDive" even when the running bundle id differs (dev builds, renamed bundles).
    public static let knownSelfIdentifiers: Set<String> = ["opendive", "com.opendive.app"]

    /// Does the `focus_app` query name OpenDive (before any resolution)?
    public static func queryNamesSelf(_ query: String, ownName: String?, ownBundleId: String?) -> Bool {
        let candidates = Set(AppNameResolver.candidateNames(for: query))
        let raw = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let own = knownSelfIdentifiers.union([ownName?.lowercased(), ownBundleId?.lowercased()].compactMap { $0 })
        return !candidates.isDisjoint(with: own) || own.contains(raw)
    }

    /// Is the resolved app OpenDive's own bundle (by bundle id or path)?
    public static func resolvedIsSelf(bundleId: String?, path: String?, ownBundleId: String?, ownPath: String?) -> Bool {
        if let id = bundleId?.lowercased() {
            if id == ownBundleId?.lowercased() || knownSelfIdentifiers.contains(id) { return true }
        }
        if let path, let ownPath {
            return URL(fileURLWithPath: path).standardizedFileURL.path == URL(fileURLWithPath: ownPath).standardizedFileURL.path
        }
        return false
    }
}
