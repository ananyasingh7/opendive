// ABOUTME: Pre-click occlusion / off-target guard (R3 + forensics A1): refuses a non-reflex pointer action whose point is
// ABOUTME: covered by, or (raw x,y) lands on, a different app's window. Pure decision over a front-to-back window stack.

import CoreGraphics
import Foundation

/// One on-screen window, Quartz global bounds, as listed front-to-back by the window server.
public struct StackWindow: Equatable, Sendable {
    public var pid: Int32
    public var bundleId: String?
    public var ownerName: String
    public var bounds: CGRect
    /// `kCGWindowLayer`: 0 = normal app windows; floating panels, Dock, menu bar, notifications are higher.
    public var layer: Int
    /// `kCGWindowAlpha`.
    public var alpha: Double

    public init(pid: Int32, bundleId: String?, ownerName: String, bounds: CGRect, layer: Int = 0, alpha: Double = 1) {
        self.pid = pid
        self.bundleId = bundleId
        self.ownerName = ownerName
        self.bounds = bounds
        self.layer = layer
        self.alpha = alpha
    }
}

public struct WindowStackSnapshot: Equatable, Sendable {
    /// Front-to-back.
    public var windows: [StackWindow]
    /// Monotonic ns when the list was read.
    public var capturedAtNs: UInt64

    public init(windows: [StackWindow], capturedAtNs: UInt64) {
        self.windows = windows
        self.capturedAtNs = capturedAtNs
    }
}

public enum OcclusionSkip: String, Sendable {
    /// No window list available in time (never waited for).
    case noInventory = "no_inventory"
    case stale
    /// The model's observation named no frontmost app.
    case noExpectedApp = "no_expected_app"
    /// The observed app has no window on screen any more (closed / hidden): nothing to protect.
    case expectedAppNotOnScreen = "expected_app_not_on_screen"
}

public enum OcclusionVerdict: Equatable, Sendable {
    case clear
    case skipped(OcclusionSkip)
    /// The click would land in `occluder` instead of the observed app. Local diagnostics only: never sent to the model.
    case occluded(occluder: StackWindow)
    /// A non-normal-layer window from another app spans the whole target window: treated as a click-through overlay.
    case overlayIgnored(overlay: StackWindow)
    /// A raw (x, y) point outside every window of the observed app lands on another regular app's window, and no
    /// `focus_app` preceded it in the batch (forensics A1: pixel-space y=94 sent clicks into Rex / Chrome). Local only.
    case offTarget(window: StackWindow)
}

public enum OcclusionGuard {
    /// A list older than this is not trusted (windows may have moved since).
    public static let maxAgeNs: UInt64 = 250_000_000
    /// Error string returned to the daemon / model. Deliberately does not name the other app.
    public static let refusal = "occluded: point covered by another app's window; re-observe"
    /// A1 error string. Deliberately does not name the app that would have been clicked.
    public static let offTargetRefusal =
        "off_target: click landed outside the active app's window; check 0..1000 normalized coordinates or call focus_app first"

    /// System surfaces that are never "another app" for the off-target rule even if listed at layer 0.
    static let systemBundleIds: Set<String> = [
        "com.apple.dock", "com.apple.systemuiserver", "com.apple.controlcenter", "com.apple.notificationcenterui",
    ]
    /// Owner names cover the rest (Finder's desktop is excluded from the list itself via `excludeDesktopElements`).
    static let systemOwnerNames: Set<String> = ["Window Server", "WindowServer", "Dock", "SystemUIServer", "Control Center",
                                                "Notification Center", "Wallpaper", "WindowManager"]

    static func isSystemSurface(_ w: StackWindow) -> Bool {
        if let bundle = w.bundleId?.lowercased(), systemBundleIds.contains(bundle) { return true }
        return systemOwnerNames.contains(w.ownerName)
    }

    /// - Parameters:
    ///   - point: global Quartz point about to be clicked.
    ///   - expectedBundleId: app the model observed (frame `frontmost_app`, or the app a preceding `focus_app` raised).
    ///   - viaElement: the target came from an `element_id` of that app's AX tree.
    ///   - focusedInBatch: a `focus_app` ran earlier in this batch: cross-app raw clicks are then deliberate (A1 off).
    ///   - ownPID: OpenDive's own windows (orb, controls, caption, overlay) are never occluders.
    public static func check(point: CGPoint, expectedBundleId: String?, viaElement: Bool, focusedInBatch: Bool = false,
                             stack: WindowStackSnapshot?, nowNs: UInt64, ownPID: Int32) -> OcclusionVerdict {
        guard let stack, !stack.windows.isEmpty else { return .skipped(.noInventory) }
        let age = nowNs >= stack.capturedAtNs ? nowNs - stack.capturedAtNs : 0
        guard age < maxAgeNs else { return .skipped(.stale) }
        guard let expected = expectedBundleId?.lowercased(), !expected.isEmpty else { return .skipped(.noExpectedApp) }

        let visible = stack.windows.filter { w in
            w.pid != ownPID && w.alpha > 0.01 && w.layer >= 0 && w.layer < 1000 && w.bounds.width > 1 && w.bounds.height > 1
        }
        func isExpected(_ w: StackWindow) -> Bool { w.bundleId?.lowercased() == expected }
        let expectedWindows = visible.filter(isExpected)
        guard !expectedWindows.isEmpty else { return .skipped(.expectedAppNotOnScreen) }

        // Topmost window under the point decides where the click goes.
        guard let top = visible.first(where: { $0.bounds.contains(point) }) else { return .clear } // desktop
        if isExpected(top) { return .clear }
        let expectedPIDs = Set(expectedWindows.map(\.pid))
        if expectedPIDs.contains(top.pid) { return .clear }

        // A different app is on top. Inside one of the observed app's windows (now covered) or an element from its AX
        // tree: occlusion. A raw point outside all of them: off-target, unless the batch focused another app first or
        // the window is a system surface (menu bar, Dock, menu extras: layer > 0 or a system owner).
        let coveredTargets = expectedWindows.filter { $0.bounds.contains(point) }
        if coveredTargets.isEmpty, !viaElement {
            if !focusedInBatch, top.layer == 0, !isSystemSurface(top) { return .offTarget(window: top) }
            return .clear
        }

        // Full-cover non-normal-layer windows (screen-annotation / recorder overlays) are almost always click-through.
        if top.layer > 0, !coveredTargets.isEmpty, coveredTargets.allSatisfy({ top.bounds.contains($0.bounds) }) {
            return .overlayIgnored(overlay: top)
        }
        return .occluded(occluder: top)
    }
}
