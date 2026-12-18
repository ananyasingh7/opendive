// ABOUTME: OS-version-aware wording for the input-control permission. macOS 27.3 moves synthetic-input control under
// ABOUTME: "System & App Protection Override" alongside Accessibility, so onboarding / troubleshooting copy follows the OS.

import Foundation

public struct ControlPermissionCopy: Equatable, Sendable {
    /// First macOS release that gates synthetic input behind "System & App Protection Override".
    public static let protectionOverrideSince = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
    public static let protectionOverrideName = "System & App Protection Override"

    /// The OS needs the extra override switch as well as Accessibility.
    public let needsProtectionOverride: Bool

    public init(os: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) {
        needsProtectionOverride = Self.atLeast(os, Self.protectionOverrideSince)
    }

    static func atLeast(_ v: OperatingSystemVersion, _ min: OperatingSystemVersion) -> Bool {
        (v.majorVersion, v.minorVersion, v.patchVersion) >= (min.majorVersion, min.minorVersion, min.patchVersion)
    }

    /// Onboarding row title.
    public var title: String {
        needsProtectionOverride ? "Accessibility + \(Self.protectionOverrideName)" : "Accessibility"
    }

    /// Onboarding row detail.
    public var detail: String {
        let base = "AXUIElement grounding, CGEvent input, and physical mouse takeover"
        return needsProtectionOverride ? "\(base) · macOS 27.3+ also needs \(Self.protectionOverrideName)" : base
    }

    /// Where to flip the switch(es), for troubleshooting text and failure captions.
    public var settingsPath: String {
        let accessibility = "System Settings › Privacy & Security › Accessibility"
        return needsProtectionOverride
            ? "\(accessibility), then Privacy & Security › \(Self.protectionOverrideName)"
            : accessibility
    }

    /// Short line for menus and failed-check captions.
    public var missingHint: String {
        needsProtectionOverride
            ? "Allow OpenDive in Accessibility and \(Self.protectionOverrideName)"
            : "Allow OpenDive in Accessibility"
    }
}
