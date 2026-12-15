// ABOUTME: Harness-only guard: keyboard input from --live-selftest / --perf-bench is posted only while OpenDive's own
// ABOUTME: scratch window is verifiably frontmost and key, so a slow or refused activation never types into the user's app.
import AppKit

@MainActor
enum KeyboardFocusGuard {
    /// True when this process is the frontmost app (per the system, not NSApp) and `window` is its key window.
    static func ownsKeyboard(_ window: NSWindow) -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
            && NSApp.isActive && window.isKeyWindow
    }

    /// Activates and keys `window` (optionally focusing `responder`), then waits up to `timeout` for the system to
    /// agree. Cooperative activation (macOS 14+) can lag or refuse: the live self-test once typed a trial into Chrome
    /// because a fixed 400 ms wait was not enough. Callers must skip keyboard input when this returns false.
    static func acquire(_ window: NSWindow, responder: NSResponder? = nil, timeout: TimeInterval = 3) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var nextRequest = Date.distantPast
        if let responder { window.makeFirstResponder(responder) } // also when we are already frontmost
        while Date() < deadline {
            // Cooperative activation may ignore a background app's first request while the user is active elsewhere
            // (live: Messages frontmost, first request refused for 1.5 s, the next one honoured): ask again every 250 ms.
            if Date() >= nextRequest, !ownsKeyboard(window) {
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                if let responder { window.makeFirstResponder(responder) }
                nextRequest = Date().addingTimeInterval(0.25)
            }
            if ownsKeyboard(window) {
                try? await Task.sleep(nanoseconds: 100_000_000) // let the first responder settle
                return ownsKeyboard(window)
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        Flight.rec("selftest", "keyboard_focus.refused", [
            "frontmost": .string(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-"),
        ])
        return false
    }
}
