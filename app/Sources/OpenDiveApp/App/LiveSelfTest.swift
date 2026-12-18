// ABOUTME: `--live-selftest <report>`: drives the real ActionExecutor + AXSnapshotter on this Mac's displays and Calendar
// ABOUTME: (cursor mapping, type_text into an in-app scratch field, focus_app, AX round trip + survey). Never edits app data.

import AppKit
import ApplicationServices
import OpenDiveCore
import os

@MainActor
enum LiveSelfTest {
    struct Request {
        let reportPath: String
    }

    private static let log = Logger(subsystem: "com.opendive.app", category: "selftest")
    private static let marker = "OpenDive selftest"

    /// `--ax-dump <report>`: read-only dump of Calendar's Edit-menu undo/redo titles and every node mentioning an event
    /// title we care about. Never posts input.
    static func dumpRequested(from args: [String] = CommandLine.arguments) -> String? {
        guard let flag = args.firstIndex(of: "--ax-dump"), flag + 1 < args.count else { return nil }
        return args[flag + 1]
    }

    static func dumpCalendar(to path: String) {
        var lines: [String] = []
        defer { try? (lines.joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8) }
        guard AXIsProcessTrusted(), let cal = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.iCal").first else {
            lines.append("not trusted or Calendar not running")
            return
        }
        let app = AXUIElementCreateApplication(cal.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.3)
        func attr(_ e: AXUIElement, _ a: String) -> AnyObject? {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
        }
        // Edit menu: "Undo …" / "Redo …" titles reveal what the last operations were.
        if let bar = attr(app, kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID() {
            for top in (attr(bar as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { // swiftlint:disable:this force_cast
                guard (attr(top, kAXTitleAttribute) as? String) == "Edit" else { continue }
                for menu in (attr(top, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
                    for item in (attr(menu, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
                        let title = attr(item, kAXTitleAttribute) as? String ?? ""
                        if title.hasPrefix("Undo") || title.hasPrefix("Redo") {
                            lines.append("menu: \(title) enabled=\(attr(item, kAXEnabledAttribute) as? Bool ?? false)")
                        }
                    }
                }
            }
        }
        var queue: [(AXUIElement, String)] = [(app, "app")]
        var head = 0
        while head < queue.count, head < 8000 {
            let (node, path) = queue[head]
            head += 1
            let role = attr(node, kAXRoleAttribute) as? String ?? "?"
            let texts = [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute].compactMap { attr(node, $0) as? String }
            if texts.contains(where: { $0.contains("New Event") || $0.contains(marker) }) {
                var frame = "-"
                if let p = attr(node, kAXPositionAttribute), let s = attr(node, kAXSizeAttribute) {
                    var pt = CGPoint.zero, sz = CGSize.zero
                    AXValueGetValue(p as! AXValue, .cgPoint, &pt) // swiftlint:disable:this force_cast
                    AXValueGetValue(s as! AXValue, .cgSize, &sz) // swiftlint:disable:this force_cast
                    frame = "(\(Int(pt.x)),\(Int(pt.y)) \(Int(sz.width))x\(Int(sz.height)))"
                }
                lines.append("node \(path)/\(role) frame=\(frame) texts=\(texts.map { String($0.prefix(120)) })")
            }
            for child in (attr(node, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
                queue.append((child, "\(path)/\(role)"))
            }
        }
        lines.append("walked \(head) nodes")
    }

    static func request(from args: [String] = CommandLine.arguments) -> Request? {
        guard let flag = args.firstIndex(of: "--live-selftest"), flag + 1 < args.count else { return nil }
        return Request(reportPath: args[flag + 1])
    }

    static func run(_ request: Request) async -> Bool {
        var lines: [String] = []
        var failures = 0
        func note(_ line: String) {
            lines.append(line)
            log.notice("\(line, privacy: .public)")
        }
        func check(_ ok: Bool, _ line: String) {
            if !ok { failures += 1 }
            note("\(ok ? "PASS" : "FAIL") \(line)")
        }
        defer { try? (lines.joined(separator: "\n") + "\n").write(toFile: request.reportPath, atomically: true, encoding: .utf8) }

        guard AXIsProcessTrusted() else {
            check(false, "Accessibility not granted to this OpenDive build — \(ControlPermissionCopy().settingsPath)")
            return false
        }
        // Flight recorder on for the run (use `open --env OPENDIVE_LOG_DIR=<dir>` to keep it out of the real logs).
        // Pre-flight + per-step guard: a system authentication dialog aborts the run before any further input.
        let gate = LiveInputGate.harness
        gate.reset()
        func step(_ name: String) -> Bool {
            guard !gate.clear(name) else { return true }
            check(false, gate.abortReason ?? "ABORTED before \(name)")
            Flight.rec("selftest", "aborted.protected_ui", ["step": .string(name)])
            return false
        }
        guard step("pre-flight") else { return false }
        FlightRecorder.app.isEnabled = true
        Flight.rec("selftest", "start", ["report": .string(request.reportPath)])
        Flight.rec("selftest", "secret_probe", payload: SessionConfigUpdatePayload(openrouterApiKey: "sk-or-selftest-DO-NOT-WRITE"),
                   extra: ["token": .string("selftest-token-DO-NOT-WRITE")])
        let executor = ActionExecutor()
        let ax = AXSnapshotter()
        let previousApp = NSWorkspace.shared.frontmostApplication
        let savedCursor = CGEvent(source: nil)?.location ?? .zero
        let displays = DisplayCatalog.all()
        for d in displays {
            note("display id=\(d.id) \"\(d.name)\" quartz=\(AppModel.describe(d.quartzBounds)) scale=\(d.scale)")
        }

        func run(_ actions: [ActionSpec], mapper: CoordinateMapper, speed: SpeedMode = .fastest) async -> ActionResultPayload {
            // Every batch of every sub-check passes the gate (sub-checks call this closure many times).
            guard gate.clear("batch \(actions.map(\.tool.rawValue).joined(separator: ","))") else {
                return ActionResultPayload(actionId: actions.first?.actionId ?? "", batchId: nil, status: .error, completedCount: 0,
                                           elapsedMs: 0, error: gate.abortReason)
            }
            let payload = ActionExecutePayload(batchId: UUID().uuidString.lowercased(), speed: speed, stopOnUiChange: false,
                                               actions: actions)
            return await executor.execute(payload, mode: .act, mapper: mapper, hooks: ExecutorHooks())
        }
        func spec(_ tool: ActionTool, _ args: ActionArgs) -> ActionSpec {
            ActionSpec(actionId: UUID().uuidString.lowercased(), tool: tool, args: args)
        }

        guard step("1 mouse_move mapping") else { return finish(failures: failures, previousApp: previousApp, note: note) }
        // 1. Pointer mapping on every display (negative origins included): mouse_move → real cursor position.
        for d in displays {
            for (nx, ny) in [(500.0, 500.0), (100.0, 900.0)] {
                let result = await run([spec(.mouseMove, ActionArgs(x: nx, y: ny))], mapper: d.mapper)
                let expected = d.mapper.globalPoint(nx: nx, ny: ny)
                func landed(_ p: CGPoint) -> Bool { abs(p.x - expected.x) <= 1.5 && abs(p.y - expected.y) <= 1.5 }
                // WindowServer applies a posted move asynchronously: under load the first read can still return the
                // previous position (live: every "actual" equalled the prior step's target). Poll up to 250 ms.
                var actual = CGEvent(source: nil)?.location ?? .zero
                var waitedMs = 0
                while !landed(actual), waitedMs < 250 {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                    waitedMs += 5
                    actual = CGEvent(source: nil)?.location ?? .zero
                }
                let ok = result.status == .ok && landed(actual)
                check(ok, "mouse_move display \(d.id) (\(Int(nx)),\(Int(ny))) expected=(\(Int(expected.x)),\(Int(expected.y))) actual=(\(Int(actual.x)),\(Int(actual.y)))" +
                      (waitedMs > 0 ? " settled after \(waitedMs) ms" : ""))
            }
        }
        CGWarpMouseCursorPosition(savedCursor)

        guard step("1b typing") else { return finish(failures: failures, previousApp: previousApp, note: note) }
        // 1b. type_text through the real executor into a native AppKit field in OpenDive's own scratch window (safe: no
        // other app's data). A ⌘ chord right before typing proves modifier flags never leak into the text.
        await typingChecks(mapper: displays.first?.mapper ?? CoordinateMapper(displayBounds: .zero), check: check) { actions, mapper, speed in
            await run(actions, mapper: mapper, speed: speed)
        }

        guard step("1c click pacing") else { return finish(failures: failures, previousApp: previousApp, note: note) }
        // 1c. Phase 2 pacing: clicks, double-clicks and repeated key_press on native controls, Normal and Fastest.
        await clickChecks(check: check) { actions, mapper, speed in
            await run(actions, mapper: mapper, speed: speed)
        }

        guard step("2 focus_app") else { return finish(failures: failures, previousApp: previousApp, note: note) }
        // 2. focus_app through the real executor.
        let focus = await run([spec(.focusApp, ActionArgs(appName: "Calendar"))], mapper: displays.first?.mapper ?? CoordinateMapper(displayBounds: .zero))
        try? await Task.sleep(nanoseconds: 600_000_000)
        let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-"
        check(focus.status == .ok && frontBundle == "com.apple.iCal", "focus_app Calendar status=\(focus.status.rawValue) frontmost=\(frontBundle) \(focus.elapsedMs)ms")

        guard step("3 AX round trip") else { return finish(failures: failures, previousApp: previousApp, note: note) }
        // 3. Capture geometry for Calendar's window + AX element round trip (AX frame → 0..1000 → global → hit-test).
        guard let front = DisplayCatalog.frontmostWindow(),
              let displayID = DisplayCatalog.displayID(containing: front.bounds, in: displays),
              let display = displays.first(where: { $0.id == displayID }) else {
            check(false, "no Calendar window found")
            return finish(failures: failures, previousApp: previousApp, note: note)
        }
        let region = CaptureViewport.region(display: display.quartzBounds, anchor: front.bounds, attached: front.attached, previous: nil,
                                                framing: .tight)
        let mapper = CoordinateMapper(displayBounds: region, surfaceBounds: display.quartzBounds)
        let frame = FrameComposer.targetSize(source: region.size, maxEdge: 1440)
        let fullFrame = FrameComposer.targetSize(source: display.quartzBounds.size, maxEdge: 1440)
        note("Calendar window=\(AppModel.describe(front.bounds)) on display \(display.id); capture region=\(AppModel.describe(region)) → frame \(Int(frame.width))x\(Int(frame.height)) (whole display would be \(Int(fullFrame.width))x\(Int(fullFrame.height)))")

        let snapshot = ax.snapshot(display: mapper, blocklist: SensitiveAppBlocklist())
        let systemWide = AXUIElementCreateSystemWide()
        // miss = mapped centre lands outside the element's live frame (a mapping bug); occluded = centre is right but
        // another app's window (e.g. a floating Siri panel) answers the hit-test, which says nothing about mapping.
        var hits = 0, misses = 0, occluded = 0
        for element in snapshot.elements.prefix(60) {
            guard let live = ax.liveFrame(of: element.id), element.bounds.count == 4 else { continue }
            let b = element.bounds.map(Double.init)
            let center = mapper.globalPoint(nx: (b[0] + b[2]) / 2, ny: (b[1] + b[3]) / 2)
            var hit: AXUIElement?
            let inside = live.insetBy(dx: -3, dy: -3).contains(center)
            var hitPID: pid_t = 0
            if AXUIElementCopyElementAtPosition(systemWide, Float(center.x), Float(center.y), &hit) == .success, let hit {
                AXUIElementGetPid(hit, &hitPID)
            }
            if inside, hitPID == front.pid { hits += 1 } else if inside, hitPID != 0 {
                occluded += 1
                let owner = NSRunningApplication(processIdentifier: hitPID)?.localizedName ?? "pid \(hitPID)"
                if occluded <= 5 { note("  occluded \(element.id) \(element.role) live=\(AppModel.describe(live)) by \(owner)") }
            } else {
                misses += 1
                if misses <= 5 { note("  miss \(element.id) \(element.role) live=\(AppModel.describe(live)) center=(\(Int(center.x)),\(Int(center.y))) hitPID=\(hitPID)") }
            }
        }
        check(hits > 0 && misses <= max(2, hits / 10),
              "AX round trip: \(hits) elements hit-test back into Calendar at their mapped centre, \(misses) misses, \(occluded) occluded by other windows (of \(snapshot.elements.count))")

        guard step("3b Calendar search typing") else { return finish(failures: failures, previousApp: previousApp, note: note) }
        // 3b. Phase 3 typing speed into a real third-party field (Calendar search; cleared afterwards).
        await calendarSearchTyping(pid: front.pid, snapshot: snapshot, mapper: mapper, check: check, note: note,
                                   resnapshot: { ax.snapshot(display: mapper, blocklist: SensitiveAppBlocklist()) }) { actions, mapper, speed in
            await run(actions, mapper: mapper, speed: speed)
        }

        // 4. Read-only: what ⌘N (as KeyMap encodes it) triggers in Calendar's menus. Creating events is deliberately not
        // automated here: a cleanup that used undo removed an event that predated the test (see handoff).
        if let chord = try? KeyMap.chord(["cmd", "n"]) {
            let item = menuItem(in: AXUIElementCreateApplication(front.pid), commandChar: "N", modifiers: 0)
            check(chord.keyCode == 45 && chord.modifiers == .command && item != nil,
                  "⌘N → keyCode \(chord.keyCode.map(String.init) ?? "-") + command; Calendar menu item for ⌘N: \(item ?? "none")")
        }

        guard step("5 AX survey") else { return finish(failures: failures, previousApp: previousApp, note: note) }
        // 5. Read-only AX survey of what the model gets as element_ids in Calendar and Messages (no input posted).
        surveyAX(app: "Calendar", ax: ax, displays: displays, note: note)
        let messages = await run([spec(.focusApp, ActionArgs(appName: "Messages"))], mapper: displays.first?.mapper ?? CoordinateMapper(displayBounds: .zero))
        try? await Task.sleep(nanoseconds: 900_000_000)
        if messages.status == .ok { surveyAX(app: "Messages", ax: ax, displays: displays, note: note) }

        // 6. Flight recorder: the run above must be in the JSONL, with secrets redacted.
        FlightRecorder.app.flush()
        let logURL = FlightRecorder.app.currentFileURL
        let logText = logURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        let events = ["\"batch.execute\"", "\"batch.result\"", "\"pointer\"", "\"focus_app.frontmost\"", "\"snapshot\""]
        let missing = events.filter { !logText.contains($0) }
        let leaked = logText.contains("DO-NOT-WRITE")
        let typedLogged = logText.contains("Lunch @ 12:30?")
        let linked = (try? FileManager.default.destinationOfSymbolicLink(atPath: FlightRecorder.app.latestLink.path))
            .map { $0 == "app/\(logURL?.lastPathComponent ?? "")" } ?? false
        check(logURL != nil && missing.isEmpty && !leaked && typedLogged && linked,
              "flight recorder \(logURL?.path ?? "none"): \(logText.split(separator: "\n").count) lines, missing=\(missing) " +
              "secrets_leaked=\(leaked) type_text_logged=\(typedLogged) latest_symlink=\(linked)")
        return finish(failures: failures, previousApp: previousApp, note: note)
    }

    /// Types into a scratch NSTextField at both speeds and compares exactly (incl. shifted punctuation, non-ASCII, emoji,
    /// Return submit and clear_first).
    private static func typingChecks(
        mapper: CoordinateMapper, check: (Bool, String) -> Void,
        run: (_ actions: [ActionSpec], _ mapper: CoordinateMapper, _ speed: SpeedMode) async -> ActionResultPayload
    ) async {
        func spec(_ tool: ActionTool, _ args: ActionArgs) -> ActionSpec {
            ActionSpec(actionId: UUID().uuidString.lowercased(), tool: tool, args: args)
        }
        let recorder = SubmitRecorder()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 120), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.title = "OpenDive type_text self-test"
        window.isReleasedWhenClosed = false
        window.level = .floating
        let field = NSTextField(frame: NSRect(x: 20, y: 40, width: 580, height: 28))
        field.target = recorder
        field.action = #selector(SubmitRecorder.submitted(_:))
        window.contentView?.addSubview(field)
        window.center()
        defer { window.orderOut(nil) }

        func prepare(_ initial: String) async -> Bool {
            field.stringValue = initial
            recorder.value = nil
            // Keyboard input only once OpenDive is verifiably frontmost: a fixed wait once typed a trial into Chrome.
            return await KeyboardFocusGuard.acquire(window, responder: field)
        }

        // Real keystrokes: the 78-char sample is non-ASCII (never pasted below 80), the 25-char one is under the Fastest
        // paste threshold. Each runs 3× per speed: Phase 3 pacing (~7 / ~4 ms per char) must be lossless every time.
        let sample = "Lunch @ 12:30? ~$15 (50% off) {ok} [x] <y> a_b+c=d|e/f\\g; \"q\" 'r' `s` - café 🙂"
        let short = "the quick brown fox jumps"
        assert(sample.count <= InputPolicy.pasteThreshold && !InputPolicy.shouldPaste(sample, speed: .fastest))
        assert(!InputPolicy.shouldPaste(short, speed: .fastest))
        for text in [short, sample] {
            for speed in [SpeedMode.normal, .fastest] {
                var exact = 0, submitted = 0, worst = "", ms: [Int] = []
                for _ in 0..<3 {
                    let ready = await prepare("")
                    guard ready else {
                        ms.append(-1)
                        worst = "<input skipped: OpenDive not frontmost>"
                        continue
                    }
                    let started = Date()
                    let result = await run([spec(.keyPress, ActionArgs(keys: ["cmd", "a"])),
                                            spec(.typeText, ActionArgs(text: text, submit: true))], mapper, speed)
                    ms.append(Int(Date().timeIntervalSince(started) * 1000))
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    let typed = field.stringValue
                    if ready, result.status == .ok, typed == text { exact += 1 } else { worst = typed }
                    if recorder.value == text { submitted += 1 }
                }
                check(exact == 3 && submitted == 3,
                      "type_text \(speed.rawValue) \(text.count) chars ×3: exact \(exact)/3 submitted \(submitted)/3 in \(ms) ms" +
                      (worst.isEmpty ? "" : " got=\"\(worst)\""))
            }
        }

        // Clipboard paste (Fastest ≥40-char ASCII, any speed >80): needs an Edit ▸ Paste key equivalent, which this
        // accessory app gets from a temporary main menu. The user's clipboard must come back unchanged.
        let savedMenu = NSApp.mainMenu
        NSApp.mainMenu = Self.pasteMenu()
        defer { NSApp.mainMenu = savedMenu }
        let original = NSPasteboard.general.string(forType: .string)
        let originalTypes = NSPasteboard.general.pasteboardItems?.first?.types.map(\.rawValue) ?? []
        for (label, text, speed) in [("fastest 45-char ASCII", String(repeating: "paste-me ", count: 5), SpeedMode.fastest),
                                     ("normal 120-char", String(repeating: "long paste text ", count: 7) + "end", SpeedMode.normal)] {
            guard await prepare("") else {
                check(false, "paste \(label): input skipped, OpenDive not frontmost")
                continue
            }
            let started = Date()
            let result = await run([spec(.typeText, ActionArgs(text: text))], mapper, speed)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            try? await Task.sleep(nanoseconds: 500_000_000) // past the 250 ms clipboard restore
            let restored = NSPasteboard.general.string(forType: .string) == original
                && (NSPasteboard.general.pasteboardItems?.first?.types.map(\.rawValue) ?? []) == originalTypes
            check(result.status == .ok && field.stringValue == text && restored,
                  "paste \(label): exact=\(field.stringValue == text) in \(ms) ms, clipboard restored=\(restored)")
        }
        if await prepare("stale text") {
            let result = await run([spec(.typeText, ActionArgs(text: "Fresh", clearFirst: true))], mapper, .normal)
            try? await Task.sleep(nanoseconds: 300_000_000)
            check(result.status == .ok && field.stringValue == "Fresh",
                  "type_text clear_first: field=\"\(field.stringValue)\" status=\(result.status.rawValue)")
        } else {
            check(false, "type_text clear_first: input skipped, OpenDive not frontmost")
        }
        let bad = await run([spec(.keyPress, ActionArgs(keys: ["right+right+down"]))], mapper, .normal)
        check(bad.status == .error && (bad.error ?? "").contains("Multiple non-modifier keys"),
              "key_press right+right+down rejected: status=\(bad.status.rawValue) error=\(bad.error ?? "-")")
    }

    /// Element ids the model would get for the frontmost app: counts per role and every input/control label.
    /// Static text and values are not reported (they may hold the user's messages).
    private static func surveyAX(app: String, ax: AXSnapshotter, displays: [DisplayInfo], note: (String) -> Void) {
        guard let front = DisplayCatalog.frontmostWindow(),
              let id = DisplayCatalog.displayID(containing: front.bounds, in: displays),
              let display = displays.first(where: { $0.id == id }) else {
            note("AX survey \(app): no window")
            return
        }
        let region = CaptureViewport.region(display: display.quartzBounds, anchor: front.bounds, attached: front.attached, previous: nil,
                                                framing: .tight)
        let snapshot = ax.snapshot(display: CoordinateMapper(displayBounds: region, surfaceBounds: display.quartzBounds),
                                   blocklist: SensitiveAppBlocklist())
        var roles: [String: Int] = [:]
        for element in snapshot.elements { roles[element.role, default: 0] += 1 }
        note("AX survey \(front.owner): \(snapshot.elements.count) elements in \(String(format: "%.1f", snapshot.elapsedMs))ms " +
             "window=\(AppModel.describe(front.bounds)) attached=\(front.attached.count) roles=\(roles.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ","))")
        for element in snapshot.elements where AXSnapshotter.inputRoles.contains(element.role) || element.role == "AXButton" {
            note("  \(element.id) \(element.role) label=\(element.label.map { "\"\($0.prefix(40))\"" } ?? "-") bounds=\(element.bounds)")
        }
    }

    /// Title of the menu item bound to `commandChar` with `modifiers` (AX encoding: 0 = ⌘ only), read-only.
    private static func menuItem(in app: AXUIElement, commandChar: String, modifiers: Int) -> String? {
        func attr(_ e: AXUIElement, _ a: String) -> AnyObject? {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
        }
        guard let bar = attr(app, kAXMenuBarAttribute), CFGetTypeID(bar) == AXUIElementGetTypeID() else { return nil }
        var queue: [AXUIElement] = [bar as! AXUIElement] // swiftlint:disable:this force_cast
        var head = 0
        while head < queue.count, head < 3000 {
            let node = queue[head]
            head += 1
            if (attr(node, kAXMenuItemCmdCharAttribute) as? String)?.uppercased() == commandChar,
               (attr(node, kAXMenuItemCmdModifiersAttribute) as? Int ?? -1) == modifiers {
                return attr(node, kAXTitleAttribute) as? String
            }
            queue.append(contentsOf: (attr(node, kAXChildrenAttribute) as? [AXUIElement]) ?? [])
        }
        return nil
    }

    private static func finish(failures: Int, previousApp: NSRunningApplication?, note: (String) -> Void) -> Bool {
        if let url = previousApp?.bundleURL, previousApp?.bundleIdentifier != "com.apple.iCal" {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
        note(failures == 0 ? "RESULT: all checks passed" : "RESULT: \(failures) check(s) failed")
        return failures == 0
    }
}

extension LiveSelfTest {
    /// NSButton presses, NSView double-click recognition and `key_press` repeats into an NSTextField, each at Normal and
    /// Fastest pacing: proves the shorter holds/hover (Phase 2) never drop a click or key on native controls.
    fileprivate static func clickChecks(
        check: (Bool, String) -> Void,
        run: (_ actions: [ActionSpec], _ mapper: CoordinateMapper, _ speed: SpeedMode) async -> ActionResultPayload
    ) async {
        func spec(_ tool: ActionTool, _ args: ActionArgs) -> ActionSpec {
            ActionSpec(actionId: UUID().uuidString.lowercased(), tool: tool, args: args)
        }
        let counter = ClickCounter()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 220), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "OpenDive click self-test"
        window.isReleasedWhenClosed = false
        window.level = .floating
        let button = NSButton(title: "Press", target: counter, action: #selector(ClickCounter.pressed(_:)))
        button.frame = NSRect(x: 20, y: 150, width: 120, height: 32)
        let pad = DoubleClickPad(frame: NSRect(x: 180, y: 120, width: 140, height: 80))
        let field = NSTextField(frame: NSRect(x: 20, y: 30, width: 480, height: 28))
        [button, pad, field].forEach { window.contentView?.addSubview($0) }
        window.center()
        defer { window.orderOut(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try? await Task.sleep(nanoseconds: 400_000_000)

        guard let screen = window.screen, let displayID = DisplayCatalog.displayID(of: screen),
              let display = DisplayCatalog.display(id: displayID) else {
            check(false, "click checks: no screen for the scratch window")
            return
        }
        let mapper = display.mapper
        func norm(_ view: NSView) -> ActionArgs {
            let cocoa = window.convertToScreen(view.convert(view.bounds, to: nil))
            let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? 0
            let q = CGPoint(x: cocoa.midX, y: primaryMaxY - cocoa.midY)
            let b = mapper.displayBounds
            return ActionArgs(x: Double((q.x - b.minX) / b.width * 1000), y: Double((q.y - b.minY) / b.height * 1000))
        }
        for speed in [SpeedMode.normal, .fastest] {
            counter.presses = 0
            let started = Date()
            var ok = 0
            for _ in 0..<15 where await run([spec(.mouseClick, norm(button))], mapper, speed).status == .ok { ok += 1 }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            try? await Task.sleep(nanoseconds: 200_000_000)
            check(counter.presses == 15 && ok == 15, "NSButton \(speed.rawValue): \(counter.presses)/15 presses in \(ms) ms")

            pad.doubleClicks = 0
            pad.singleClicks = 0
            var args = norm(pad)
            args.clicks = 2
            for _ in 0..<5 {
                _ = await run([spec(.mouseClick, args)], mapper, speed)
                try? await Task.sleep(nanoseconds: 600_000_000) // beyond the double-click interval between pairs
            }
            check(pad.doubleClicks == 5, "double-click \(speed.rawValue): \(pad.doubleClicks)/5 recognized (clickCount==2), singles=\(pad.singleClicks)")

            field.stringValue = ""
            guard await KeyboardFocusGuard.acquire(window, responder: field) else {
                check(false, "key_press repeat 20 \(speed.rawValue): input skipped, OpenDive not frontmost")
                continue
            }
            let keys = await run([spec(.keyPress, ActionArgs(keys: ["x"], repeat: 20))], mapper, speed)
            try? await Task.sleep(nanoseconds: 250_000_000)
            check(keys.status == .ok && field.stringValue == String(repeating: "x", count: 20),
                  "key_press repeat 20 \(speed.rawValue): got \(field.stringValue.count) chars in \(keys.elapsedMs) ms")
            window.makeFirstResponder(nil)
        }
    }
}

@MainActor
private final class ClickCounter: NSObject {
    var presses = 0
    @objc func pressed(_ sender: NSButton) { presses += 1 }
}

private final class DoubleClickPad: NSView {
    var doubleClicks = 0
    var singleClicks = 0
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { doubleClicks += 1 } else if event.clickCount == 1 { singleClicks += 1 }
    }
}

extension LiveSelfTest {
    /// Minimal main menu so ⌘V reaches the first responder's `paste:` in this menu-less accessory app.
    static func pasteMenu() -> NSMenu {
        let main = NSMenu()
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let edit = NSMenu(title: "Edit")
        edit.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = edit
        main.addItem(editItem)
        return main
    }

    /// type_text into Calendar's search field (harmless UI state; cleared afterwards): proves Phase 3 typing speed is
    /// lossless in a real third-party AppKit text field, read back through AX.
    fileprivate static func calendarSearchTyping(
        pid: pid_t, snapshot: AXSnapshot, mapper: CoordinateMapper, check: (Bool, String) -> Void, note: (String) -> Void,
        resnapshot: () -> AXSnapshot,
        run: (_ actions: [ActionSpec], _ mapper: CoordinateMapper, _ speed: SpeedMode) async -> ActionResultPayload
    ) async {
        func spec(_ tool: ActionTool, _ args: ActionArgs) -> ActionSpec {
            ActionSpec(actionId: UUID().uuidString.lowercased(), tool: tool, args: args)
        }
        func center(_ element: AXElementInfo) -> ActionSpec {
            let b = element.bounds.map(Double.init)
            return spec(.mouseClick, ActionArgs(x: (b[0] + b[2]) / 2, y: (b[1] + b[3]) / 2))
        }
        func searchField(in snap: AXSnapshot) -> AXElementInfo? {
            snap.elements.first(where: {
                $0.bounds.count == 4 && ($0.role == "AXSearchField" ||
                    ($0.role == "AXTextField" && ($0.label ?? "").lowercased().contains("search")))
            })
        }
        var found = searchField(in: snapshot)
        // Newer Calendar collapses search behind a toolbar "Search" button; expanding it is harmless UI state.
        if found == nil, let button = snapshot.elements.first(where: {
            $0.role == "AXButton" && ($0.label ?? "").lowercased() == "search" && $0.bounds.count == 4
        }) {
            _ = await run([center(button)], mapper, .normal)
            try? await Task.sleep(nanoseconds: 500_000_000)
            found = searchField(in: resnapshot())
            note("Calendar search was collapsed behind \(button.id) AXButton \"Search\"; expanded → field \(found.map { "\($0.id) \($0.role)" } ?? "still missing")")
        }
        guard let search = found else {
            check(false, "Calendar search field not found in AX snapshot")
            return
        }
        let app = AXUIElementCreateApplication(pid)
        func focusedValue() -> String? {
            var focused: CFTypeRef?
            guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
                  let element = focused, CFGetTypeID(element) == AXUIElementGetTypeID() else { return nil }
            var value: CFTypeRef?
            // swiftlint:disable:next force_cast
            guard AXUIElementCopyAttributeValue(element as! AXUIElement, kAXValueAttribute as CFString, &value) == .success else { return nil }
            return value as? String
        }
        let click = center(search)
        for (text, speed) in [("quick brown fox 1234 xyzq", SpeedMode.normal), ("quick brown fox 1234 xyzq", .fastest),
                              ("Lunch @ 12:30? ~$15 (50% off) {ok} [x] <y> a_b+c=d|e/f; \"q\" 'r' - cafe", .fastest)] {
            _ = await run([click], mapper, .normal)
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                check(false, "Calendar search type_text: input skipped, Calendar is no longer frontmost")
                return
            }
            let started = Date()
            let result = await run([spec(.typeText, ActionArgs(text: text, clearFirst: true))], mapper, speed)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            try? await Task.sleep(nanoseconds: 400_000_000)
            let value = focusedValue()
            // On a miss, also read the search field itself (focus may have moved to results) and name the path used.
            let path = InputPolicy.shouldPaste(text, speed: speed) ? "paste" : "typed"
            let fieldValue = value == text ? nil : searchField(in: resnapshot())?.value
            check(result.status == .ok && value == text,
                  "Calendar search type_text \(speed.rawValue) \(text.count) chars (\(path)) in \(ms) ms: exact=\(value == text)" +
                  (value == text ? "" : " got=\"\(value ?? "nil")\" field=\"\(fieldValue ?? "nil")\" status=\(result.status.rawValue)"))
        }
        // Clean up: clear the field and leave search (only into Calendar).
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
            check(false, "Calendar search cleanup skipped: Calendar is no longer frontmost")
            return
        }
        _ = await run([spec(.keyPress, ActionArgs(keys: ["cmd", "a"])), spec(.keyPress, ActionArgs(keys: ["delete"])),
                       spec(.keyPress, ActionArgs(keys: ["escape"]))], mapper, .normal)
        try? await Task.sleep(nanoseconds: 300_000_000)
        check((focusedValue() ?? "").isEmpty, "Calendar search cleared afterwards (value=\"\(focusedValue() ?? "")\")")
    }
}

/// Target for the scratch field's Return action.
@MainActor
private final class SubmitRecorder: NSObject {
    var value: String?
    @objc func submitted(_ sender: NSTextField) { value = sender.stringValue }
}
