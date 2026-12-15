// ABOUTME: Entry point for OpenDive.app: boots NSApplication with AppDelegate on the main actor.

import AppKit

MainActor.assumeIsolated {
    let app = NSApplication.shared
    if let dumpPath = LiveSelfTest.dumpRequested() {
        LiveSelfTest.dumpCalendar(to: dumpPath)
        exit(0)
    }
    if let request = LiveSelfTest.request() {
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            let passed = await LiveSelfTest.run(request)
            exit(passed ? 0 : 1)
        }
        app.run()
    }
    if let report = V11Integration.request() {
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            let ok = await V11Integration.run(reportPath: report)
            exit(ok ? 0 : 1)
        }
        app.run()
    }
    if let request = PerfBench.request() {
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            let ok = await PerfBench.run(request)
            exit(ok ? 0 : 1)
        }
        app.run()
    }
    #if DEBUG
    if PreviewRenderer.runIfRequested() { exit(0) }
    #endif
    let delegate = AppDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) {
        app.run()
    }
}
