// ABOUTME: Pre-click occlusion guard (research R3): refuses a non-reflex pointer action when the target point of the app
// ABOUTME: the model observed is now covered by a different app's window. Pure decision over a front-to-back window stack.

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
}

public enum OcclusionGuard {
    /// A list older than this is not trusted (windows may have moved since).
    public static let maxAgeNs: UInt64 = 250_000_000
    /// Error string returned to the daemon / model. Deliberately does not name the other app.
    public static let refusal = "occluded: point covered by another app's window; re-observe"

    /// - Parameters:
    ///   - point: global Quartz point about to be clicked.
    ///   - expectedBundleId: app the model observed (frame `frontmost_app`, or the app a preceding `focus_app` raised).
    ///   - viaElement: the target came from an `element_id` of that app's AX tree.
    ///   - ownPID: OpenDive's own windows (orb, controls, caption, overlay) are never occluders.
    public static func check(point: CGPoint, expectedBundleId: String?, viaElement: Bool, stack: WindowStackSnapshot?,
                             nowNs: UInt64, ownPID: Int32) -> OcclusionVerdict {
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

        // A different app is on top. Only a problem if the point was meant for the observed app: inside one of its
        // windows (now covered) or an element from its AX tree. Otherwise it is an intentional cross-window click.
        let coveredTargets = expectedWindows.filter { $0.bounds.contains(point) }
        guard !coveredTargets.isEmpty || viaElement else { return .clear }

        // Full-cover non-normal-layer windows (screen-annotation / recorder overlays) are almost always click-through.
        if top.layer > 0, !coveredTargets.isEmpty, coveredTargets.allSatisfy({ top.bounds.contains($0.bounds) }) {
            return .overlayIgnored(overlay: top)
        }
        return .occluded(occluder: top)
    }
}
