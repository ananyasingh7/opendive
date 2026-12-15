// ABOUTME: Decides when capture/overlay should move to the display holding the frontmost window: between turns, and
// ABOUTME: mid-turn right after focus_app / before a post_action frame (daemon accepts display-only config updates).

import Foundation

public enum DisplayFollowTrigger: Sendable {
    /// 5 Hz idle check while LISTENING.
    case betweenTurns
    /// A batch containing `focus_app` just succeeded (before its `action.result` is sent).
    case afterFocusApp
    /// The daemon asked for a `post_action` frame.
    case postActionFrame
}

public enum DisplayFollowPolicy {
    public static func shouldFollow(
        trigger: DisplayFollowTrigger,
        state: SessionState,
        pinnedByUser: Bool,
        assistantSpeaking: Bool,
        currentDisplay: UInt32?,
        frontmostDisplay: UInt32?
    ) -> Bool {
        guard !pinnedByUser, let frontmostDisplay, frontmostDisplay != currentDisplay else { return false }
        switch trigger {
        case .betweenTurns:
            return state == .listening && !assistantSpeaking
        case .afterFocusApp, .postActionFrame:
            // Mid-turn switch: the daemon keeps the turn on a display-only session.config_update (proposal #13).
            return state == .thinking || state == .acting || state == .listening
        }
    }
}
