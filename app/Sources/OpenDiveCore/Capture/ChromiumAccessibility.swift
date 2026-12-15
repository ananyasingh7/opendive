// ABOUTME: Decides which apps are Chromium/Electron/CEF shells that only build their AX tree on request, and which
// ABOUTME: attributes to set (`AXManualAccessibility`, falling back to `AXEnhancedUserInterface`).

import Foundation

public enum ChromiumAccessibility {
    public static let manualAttribute = "AXManualAccessibility"
    public static let enhancedAttribute = "AXEnhancedUserInterface"

    /// Chromium browsers (the browser process accepts both attributes).
    public static let browserBundleIds: Set<String> = [
        "com.google.chrome", "com.google.chrome.beta", "com.google.chrome.dev", "com.google.chrome.canary",
        "org.chromium.chromium", "com.brave.browser", "com.brave.browser.beta", "com.microsoft.edgemac",
        "com.microsoft.edgemac.beta", "company.thebrowser.browser", "com.vivaldi.vivaldi", "com.operasoftware.opera",
        "ai.perplexity.comet",
    ]

    /// Well-known Electron / CEF apps (also caught by the framework scan below).
    public static let electronBundleIds: Set<String> = [
        "com.tinyspeck.slackmacgap", "com.microsoft.vscode", "com.microsoft.vscodeinsiders", "com.todesktop.230313mzl4w4u92",
        "com.hnc.discord", "notion.id", "com.figma.desktop", "com.spotify.client", "com.github.githubclient",
        "md.obsidian", "com.linear", "com.openai.codex", "com.anthropic.claudefordesktop", "com.microsoft.teams2",
        "com.electron.dockerdesktop", "com.postmanlabs.mac", "com.1password.1password", "com.google.antigravity",
    ]

    /// Frameworks that mark an Electron / CEF / Chromium shell inside `Contents/Frameworks`.
    public static let frameworkMarkers = [
        "Electron Framework.framework", "Chromium Embedded Framework.framework", "Google Chrome Framework.framework",
        "Brave Browser Framework.framework", "Microsoft Edge Framework.framework", "Chromium Framework.framework",
    ]

    public enum Kind: Equatable, Sendable {
        case native
        case chromiumBrowser
        case electron
    }

    public static func kind(bundleId: String?, frameworkNames: [String]) -> Kind {
        let id = bundleId?.lowercased() ?? ""
        if browserBundleIds.contains(id) { return .chromiumBrowser }
        // Installed web apps (PWAs) run as `<browser id>.app.<hash>` shims.
        if browserBundleIds.contains(where: { id.hasPrefix($0 + ".app.") }) { return .chromiumBrowser }
        if electronBundleIds.contains(id) { return .electron }
        if frameworkNames.contains(where: { name in frameworkMarkers.contains(name) || name.hasSuffix("Browser Framework.framework") }) {
            return .electron
        }
        return .native
    }

    /// Attributes to try, in order. `AXEnhancedUserInterface` is only a fallback: it also turns on extra window
    /// animations that make window managers (and our own focus/viewport logic) see lagging window frames.
    public static func attributes(for kind: Kind) -> [String] {
        switch kind {
        case .native: return []
        case .chromiumBrowser, .electron: return [manualAttribute, enhancedAttribute]
        }
    }
}
