// ABOUTME: Magic-tagged CGEvent executor (SPEC §5.1/§5.2A) for pointer, keyboard, focus_app, wait, and batches.
// ABOUTME: Hard-refuses everything in Guide mode; aborts between (and within) steps the instant takeover/cancel is signalled.

import AppKit
import CoreGraphics
import OpenDiveCore
import os

/// Hooks into the rest of the app. All closures must be thread-safe; they are called from the executor task.
struct ExecutorHooks {
    /// Global Quartz point the synthetic cursor is moving through (overlay cursor + takeover anchor).
    var cursorMoved: @Sendable (CGPoint) -> Void = { _ in }
    /// A synthetic glide/drag from → to is starting (nil, nil when it ends): takeover forensics only.
    var syntheticPath: @Sendable (CGPoint?, CGPoint?) -> Void = { _, _ in }
    /// A synthetic click landed (overlay ripple).
    var clicked: @Sendable (CGPoint, String, Int) -> Void = { _, _, _ in }
    /// Live AX element frame for `element_id`.
    var elementFrame: @Sendable (String) -> CGRect? = { _ in nil }
    /// Fraction of the screen that changed since `start` (nil when unknown), for stop_on_ui_change.
    var uiChangeSince: @Sendable (Date) async -> Double? = { _ in nil }
    /// An action is about to run (live "Opening Calendar…" / "Clicking…" status).
    var actionStarted: @Sendable (ActionSpec) -> Void = { _ in }
    /// v1.3 `menu_select` (IntrospectionService): returns the pressed path, throws a model-facing error.
    var menuSelect: @Sendable ([String]?, String?) throws -> String = { _, _ in throw ActionExecutor.ExecutorError.unsupported("menu_select") }
    /// v1.3 `ax_action` (IntrospectionService).
    var axAction: @Sendable (String, NativeAXAction, String?) throws -> Void = { _, _, _ in
        throw ActionExecutor.ExecutorError.unsupported("ax_action")
    }
}

final class ActionExecutor: @unchecked Sendable {
    private struct RunState {
        var batchId: String?
        var abortRequested = false
        var completed = 0
        /// App the pointer actions of this batch are meant for (occlusion guard): the observed frontmost app, replaced by
        /// the app a `focus_app` in this batch raised.
        var expectedBundleId: String?
        /// A `focus_app` ran earlier in this batch: raw cross-app clicks are deliberate (off-target guard A1 off).
        var focusedInBatch = false
    }

    private let log = Logger(subsystem: "com.opendive.app", category: "executor")
    private let state = OSAllocatedUnfairLock(initialState: RunState())
    /// Monotonic ns of the most recent synthetic input event posted (post_action_push `last_input_at`).
    private let lastInput = OSAllocatedUnfairLock(initialState: UInt64(0))
    private static let diagnostics = DispatchQueue(label: "com.opendive.executor.diagnostics", qos: .utility)
    private let source: CGEventSource?
    /// A major UI transition (new window/sheet) during a stop_on_ui_change batch.
    private let majorChangeFraction = 0.35
    /// Frontmost app of the most recent frame sent to the model (bundle id).
    private let observedFrontmost = OSAllocatedUnfairLock<String?>(initialState: nil)
    private let ownPID = ProcessInfo.processInfo.processIdentifier
    /// Sensitive apps (Settings → Privacy): the pointer diagnostics never record AX labels inside them.
    private let sensitiveApps = OSAllocatedUnfairLock(initialState: SensitiveAppBlocklist(names: SensitiveAppBlocklist.defaultNames))

    func setSensitiveBlocklist(_ blocklist: SensitiveAppBlocklist) {
        sensitiveApps.withLock { $0 = blocklist }
    }

    init() {
        source = CGEventSource(stateID: .combinedSessionState)
        source?.userData = SyntheticEventTag.magic
        // Never suppress the user's physical input after we post events: takeover must stay instant.
        source?.localEventsSuppressionInterval = 0
        source?.setLocalEventsFilterDuringSuppressionState(
            [.permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents],
            state: .eventSuppressionStateSuppressionInterval)
    }

    var currentBatchId: String? { state.withLock { $0.batchId } }

    /// FramePipeline: the frame about to reach the model shows this app frontmost.
    func noteObservedFrontmost(bundleId: String?) {
        observedFrontmost.withLock { $0 = bundleId }
    }
    var lastInputNs: UInt64 { lastInput.withLock { $0 } }

    /// Called from the event-tap thread on takeover/kill, or on `action.cancel_batch`. Returns the aborted batch and
    /// the zero-based index of the last completed action (nil if none completed).
    @discardableResult
    func abortCurrentBatch(matching batchId: String? = nil) -> (batchId: String, lastCompletedIndex: Int?)? {
        state.withLock { s in
            guard let current = s.batchId, batchId == nil || batchId == current else { return nil }
            s.abortRequested = true
            return (current, s.completed > 0 ? s.completed - 1 : nil)
        }
    }

    private var isAborted: Bool { state.withLock { $0.abortRequested } }

    // MARK: Batch execution

    func execute(_ payload: ActionExecutePayload, mode: SessionMode, mapper: CoordinateMapper, hooks: ExecutorHooks) async -> ActionResultPayload {
        let started = Date()
        let firstId = payload.actions.first?.actionId ?? payload.batchId
        func result(_ status: ActionStatus, actionId: String, completed: Int, error: String? = nil) -> ActionResultPayload {
            let r = ActionResultPayload(actionId: actionId, batchId: payload.batchId, status: status, completedCount: completed,
                                        elapsedMs: Int(Date().timeIntervalSince(started) * 1000), error: error)
            Flight.rec("action", "batch.result", payload: r)
            return r
        }
        Flight.rec("action", "batch.execute", payload: payload, extra: [
            "mode": .string(mode.rawValue), "capture_region": Flight.rect(mapper.displayBounds),
            "surface": Flight.rect(mapper.surfaceBounds), "cursor": Flight.point(CGEvent(source: nil)?.location),
            "frontmost": .of(NSWorkspace.shared.frontmostApplication?.localizedName),
        ])

        // Never post input into a system authentication dialog or the login window (checked again before each action).
        if InputPolicy.isProtectedFrontmost(bundleId: NSWorkspace.shared.frontmostApplication?.bundleIdentifier) {
            let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
            log.error("refused batch \(payload.batchId, privacy: .public): protected system UI frontmost (\(front, privacy: .public))")
            Flight.rec("action", "refused.protected_ui", ["frontmost": .string(front)])
            return result(.error, actionId: firstId, completed: 0, error: "A system authentication dialog is frontmost (\(front)); input refused")
        }

        // Defense-in-depth Guide lock: refuse before touching anything.
        if let blocked = payload.actions.first(where: { !InputPolicy.isAllowed($0.tool, mode: mode) }) {
            log.notice("refused batch \(payload.batchId, privacy: .public) in guide mode")
            return result(.blockedGuideMode, actionId: blocked.actionId, completed: 0, error: "Guide mode: input execution is locked")
        }
        switch InputPolicy.validate(payload) {
        case .ok: break
        case .empty: return result(.error, actionId: firstId, completed: 0, error: "Empty batch")
        case .tooMany(let n): return result(.error, actionId: firstId, completed: 0, error: "Batch has \(n) actions (max 8)")
        }

        let observed = observedFrontmost.withLock { $0 }
        state.withLock { $0 = RunState(batchId: payload.batchId, abortRequested: false, completed: 0, expectedBundleId: observed) }
        defer { state.withLock { $0 = RunState() } }

        let pacing = ExecutionPacing.forSpeed(payload.speed ?? .normal)
        var completed = 0
        for (index, action) in payload.actions.enumerated() {
            if isAborted { return result(.aborted, actionId: action.actionId, completed: completed) }
            if action.tool != .wait, action.tool != .focusApp,
               InputPolicy.isProtectedFrontmost(bundleId: NSWorkspace.shared.frontmostApplication?.bundleIdentifier) {
                return result(.error, actionId: action.actionId, completed: completed,
                              error: "A system authentication dialog became frontmost; input refused")
            }
            let actionStart = Date()
            hooks.actionStarted(action)
            Flight.rec("action", "start", payload: action, extra: ["index": .of(index), "batch_id": .string(payload.batchId)])
            do {
                try await run(action, mapper: mapper, pacing: pacing, hooks: hooks)
            } catch ExecutorError.aborted {
                log.notice("action \(index, privacy: .public) \(action.tool.rawValue, privacy: .public) aborted")
                Flight.rec("action", "aborted", ["index": .of(index), "action_id": .string(action.actionId),
                                                 "tool": .string(action.tool.rawValue),
                                                 "after_ms": .of(Int(Date().timeIntervalSince(actionStart) * 1000))])
                return result(.aborted, actionId: action.actionId, completed: completed)
            } catch {
                log.error("action \(index, privacy: .public) \(action.tool.rawValue, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                Flight.rec("action", "failed", ["index": .of(index), "action_id": .string(action.actionId),
                                                "tool": .string(action.tool.rawValue), "error": .string(String(describing: error)),
                                                "after_ms": .of(Int(Date().timeIntervalSince(actionStart) * 1000))])
                return result(.error, actionId: action.actionId, completed: completed, error: String(describing: error))
            }
            log.info("action \(index, privacy: .public) \(action.tool.rawValue, privacy: .public) ok in \(Int(Date().timeIntervalSince(actionStart) * 1000), privacy: .public) ms")
            Flight.rec("action", "ok", ["index": .of(index), "action_id": .string(action.actionId), "tool": .string(action.tool.rawValue),
                                        "elapsed_ms": .of(Int(Date().timeIntervalSince(actionStart) * 1000)),
                                        "cursor": Flight.point(CGEvent(source: nil)?.location),
                                        "frontmost": .of(NSWorkspace.shared.frontmostApplication?.localizedName)])
            completed += 1
            let completedSoFar = completed
            state.withLock { $0.completed = completedSoFar }

            let isLast = index == payload.actions.count - 1
            if !isLast {
                try? interruptibleSleep(pacing.interActionDelay)
                if payload.stopOnUiChange == true, action.tool != .wait {
                    try? interruptibleSleep(pacing.settle)
                    if let changed = await hooks.uiChangeSince(actionStart), changed >= majorChangeFraction {
                        log.info("stop_on_ui_change: \(Int(changed * 100))% of screen changed after \(action.tool.rawValue, privacy: .public)")
                        Flight.rec("action", "stop_on_ui_change", ["changed_fraction": .of(changed), "after_tool": .string(action.tool.rawValue)])
                        return result(.ok, actionId: action.actionId, completed: completed, error: "stopped_on_ui_change")
                    }
                }
            }
        }
        return result(.ok, actionId: payload.actions.last?.actionId ?? firstId, completed: completed)
    }

    // MARK: Single actions

    enum ExecutorError: Error, CustomStringConvertible {
        case aborted
        case missingArgument(String)
        case eventCreationFailed
        case appNotFound(String)
        case openFailed(String, String)
        case target(TargetResolutionError)
        case keys(KeyMapError)
        /// A system authentication dialog / login window is frontmost: no synthetic input, ever.
        case protectedUI(String)
        /// R3: another app's window now covers the target. Message never names that app (it goes to the model).
        case occluded
        /// Forensics A1: a raw point landed on another regular app's window. Message never names that app.
        case offTarget
        /// v1.3 native command refused or failed; the message is model-facing and actionable.
        case native(String)
        case invalid(String)
        /// `focus_app` aimed at OpenDive itself (would toggle the session off via reopen).
        case selfFocus
        case unsupported(String)

        var description: String {
            switch self {
            case .aborted: return "aborted"
            case .missingArgument(let a): return "missing argument: \(a)"
            case .eventCreationFailed: return "CGEvent creation failed"
            case .appNotFound(let n): return "app not found: \(n)"
            case .openFailed(let n, let reason): return "could not open \(n): \(reason)"
            case .target(let e): return "target: \(e)"
            case .keys(let e): return "keys: \(e)"
            case .protectedUI(let bundle): return "a system authentication dialog is frontmost (\(bundle)); input refused"
            case .occluded: return OcclusionGuard.refusal
            case .offTarget: return OcclusionGuard.offTargetRefusal
            case .native(let message): return message
            case .selfFocus: return SelfFocusPolicy.refusal
            case .invalid(let message): return message
            case .unsupported(let tool): return "\(tool) is not available in this app build"
            }
        }
    }

    private func run(_ action: ActionSpec, mapper: CoordinateMapper, pacing: ExecutionPacing, hooks: ExecutorHooks) async throws {
        let a = action.args
        switch action.tool {
        case .mouseClick:
            // Window list read in parallel with resolve + glide + hover; checked right before mouse-down if ready.
            let windows = WindowStackPrefetch.start()
            var target = try resolve(a.x, a.y, a.elementId, mapper: mapper, hooks: hooks)
            logPointer(action, target: target, mapper: mapper, hooks: hooks)
            try glide(to: target, duration: pacing.cursorAnimation, hooks: hooks)
            // Live element re-read at click time: if the element moved during the glide, land on where it is now.
            if let id = a.elementId, let frame = hooks.elementFrame(id) {
                let now = CGPoint(x: frame.midX, y: frame.midY)
                if hypot(now.x - target.x, now.y - target.y) > 2 {
                    target = now
                    try post(mouseType: .mouseMoved, at: target, button: .left)
                    hooks.cursorMoved(target)
                }
            }
            let finalTarget = target
            try click(at: target, button: a.button ?? "left", clicks: min(max(a.clicks ?? 1, 1), 3), modifiers: a.modifiers ?? [],
                      pacing: pacing, hooks: hooks) { [self] in
                try guardOcclusion(at: finalTarget, viaElement: a.elementId != nil, windows: windows, action: action)
            }

        case .mouseMove:
            let target = try resolve(a.x, a.y, a.elementId, mapper: mapper, hooks: hooks)
            logPointer(action, target: target, mapper: mapper, hooks: hooks)
            try glide(to: target, duration: pacing.cursorAnimation, hooks: hooks, waitForArrival: true)

        case .mouseDrag:
            guard let fx = a.fromX, let fy = a.fromY, let tx = a.toX, let ty = a.toY else {
                throw ExecutorError.missingArgument("from_x/from_y/to_x/to_y")
            }
            let windows = WindowStackPrefetch.start()
            let from = mapper.globalPoint(nx: fx, ny: fy)
            let to = mapper.globalPoint(nx: tx, ny: ty)
            logPointer(action, target: from, mapper: mapper, hooks: hooks)
            try glide(to: from, duration: pacing.cursorAnimation, hooks: hooks)
            try guardOcclusion(at: from, viaElement: false, windows: windows, action: action)
            let duration = TimeInterval(min(max(a.durationMs ?? 300, 50), 5000)) / 1000
            try drag(from: from, through: MousePathPlan.samples([from, to], duration: duration), duration: duration,
                     modifiers: a.modifiers ?? [], hooks: hooks)

        case .scroll:
            if a.x != nil || a.elementId != nil {
                let target = try resolve(a.x, a.y, a.elementId, mapper: mapper, hooks: hooks)
                try glide(to: target, duration: pacing.cursorAnimation, hooks: hooks)
            }
            try scroll(dx: a.dx ?? 0, dy: a.dy ?? 0)

        case .typeText:
            guard let text = a.text else { throw ExecutorError.missingArgument("text") }
            if a.clearFirst == true {
                try keyChord(KeyChord(keyCode: 0, modifiers: .command)) // ⌘A
                try interruptibleSleep(pacing.preSubmitDelay)
                try keyChord(KeyChord(keyCode: 51, modifiers: []))      // Delete
                try interruptibleSleep(pacing.keystrokeDelay)
            }
            if InputPolicy.shouldPaste(text, speed: pacing.speed) {
                try await paste(text)
            } else {
                try typeText(text, pacing: pacing)
            }
            if a.submit == true {
                try interruptibleSleep(pacing.preSubmitDelay)
                try keyChord(KeyChord(keyCode: 36, modifiers: []))
            }

        case .keyPress:
            guard let keys = a.keys else { throw ExecutorError.missingArgument("keys") }
            let chord: KeyChord
            do { chord = try KeyMap.chord(keys) } catch let e as KeyMapError { throw ExecutorError.keys(e) }
            let repeats = min(max(a.repeat ?? 1, 1), 50)
            for n in 0..<repeats {
                try checkAbort()
                try keyChord(chord, hold: pacing.chordHold)
                if n < repeats - 1 { try interruptibleSleep(pacing.keyRepeatGap) }
            }

        case .focusApp:
            guard let name = a.appName, !name.isEmpty else { throw ExecutorError.missingArgument("app_name") }
            state.withLock { $0.focusedInBatch = true }
            try await focusApp(named: name)

        case .wait:
            try interruptibleSleep(TimeInterval(InputPolicy.clampedWaitMs(a.ms)) / 1000)

        case .menuSelect:
            // Native: no pointer motion, so no occlusion guard; the service revalidates the frontmost app + AXEnabled.
            try checkAbort()
            do {
                let pressed = try hooks.menuSelect(a.path, a.menuId)
                Flight.rec("action", "menu_select", ["action_id": .string(action.actionId), "path": .string(pressed)])
            } catch let e as IntrospectionService.NativeError {
                throw ExecutorError.native(e.description)
            }

        case .axAction:
            try checkAbort()
            guard let id = a.elementId else { throw ExecutorError.missingArgument("element_id") }
            guard let name = a.action, let kind = NativeAXAction(rawValue: name) else {
                throw ExecutorError.invalid("ax_action: action must be one of press, show_menu, confirm, increment, decrement, set_value")
            }
            if kind == .setValue, a.value == nil { throw ExecutorError.missingArgument("value") }
            do {
                try hooks.axAction(id, kind, a.value)
            } catch let e as IntrospectionService.NativeError {
                throw ExecutorError.native(e.description)
            }

        case .mousePath:
            let normalized: [CGPoint]
            do {
                normalized = try MousePathPlan.validate(points: a.points, modifiers: a.modifiers)
            } catch let e as MousePathPlan.ValidationError {
                throw ExecutorError.invalid(e.description)
            }
            let windows = WindowStackPrefetch.start()
            let global = normalized.map { mapper.globalPoint(nx: Double($0.x), ny: Double($0.y)) }
            logPointer(action, target: global[0], mapper: mapper, hooks: hooks)
            try glide(to: global[0], duration: pacing.cursorAnimation, hooks: hooks)
            // Same rules as a raw drag start: refuse stray starts on another app's window.
            try guardOcclusion(at: global[0], viaElement: false, windows: windows, action: action)
            let duration = MousePathPlan.duration(ms: a.durationMs)
            try drag(from: global[0], through: MousePathPlan.samples(global, duration: duration), duration: duration,
                     modifiers: a.modifiers ?? [], hooks: hooks)
        }
    }

    /// Handle-grade drag shared by `mouse_drag` and `mouse_path` (see `DragTiming.handle`): hover → down + hold →
    /// dragged with deltas → settle → up; the button and modifiers are always released, even on abort.
    private func drag(from start: CGPoint, through samples: [CGPoint], duration: TimeInterval, modifiers: [String],
                      hooks: ExecutorHooks) throws {
        hooks.syntheticPath(start, samples.last ?? start)
        defer { hooks.syntheticPath(nil, nil) }
        try MousePathDriver.run(
            start: start, samples: samples, modifiers: modifiers, interval: duration / Double(max(samples.count, 1)),
            timing: .handle,
            post: { [self] event in try postPathEvent(event, hooks: hooks) },
            checkAbort: { [self] in try checkAbort() },
            sleep: { Thread.sleep(forTimeInterval: $0) },
            cursor: { [self] in currentCursor() })
    }

    /// One drag event: modifier keys as key events, mouse events carrying the held flags (and deltas while dragging).
    private func postPathEvent(_ event: MousePathDriver.Event, hooks: ExecutorHooks) throws {
        switch event {
        case .keyDown(let code, let held), .keyUp(let code, let held):
            let down: Bool
            if case .keyDown = event { down = true } else { down = false }
            guard let key = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else {
                throw ExecutorError.eventCreationFailed
            }
            key.flags = Self.cgFlags(held)
            tagAndPost(key)
        case .moved(let point, let held):
            try post(mouseType: .mouseMoved, at: point, button: .left, flags: Self.cgFlags(held))
            hooks.cursorMoved(point)
        case .mouseDown(let point, let held):
            try post(mouseType: .leftMouseDown, at: point, button: .left, clickState: 1, flags: Self.cgFlags(held))
        case .dragged(let point, let delta, let held):
            guard let event = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: point,
                                      mouseButton: .left) else { throw ExecutorError.eventCreationFailed }
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.setIntegerValueField(.mouseEventDeltaX, value: Int64(delta.dx))
            event.setIntegerValueField(.mouseEventDeltaY, value: Int64(delta.dy))
            if !held.isEmpty { event.flags = Self.cgFlags(held) }
            tagAndPost(event)
            hooks.cursorMoved(point)
        case .mouseUp(let point, let held):
            try post(mouseType: .leftMouseUp, at: point, button: .left, clickState: 1, flags: Self.cgFlags(held))
        }
    }

    private func resolve(_ x: Double?, _ y: Double?, _ elementId: String?, mapper: CoordinateMapper, hooks: ExecutorHooks) throws -> CGPoint {
        do {
            return try TargetResolver.resolve(x: x, y: y, elementId: elementId, mapper: mapper, elementLookup: hooks.elementFrame)
        } catch let e as TargetResolutionError {
            throw ExecutorError.target(e)
        }
    }

    /// Persists exactly where a pointer action lands: normalized input or element frame → global Quartz point, and
    /// which window is under it (live test: clicks reported ok but nothing happened in Calendar).
    private func logPointer(_ action: ActionSpec, target: CGPoint, mapper: CoordinateMapper, hooks: ExecutorHooks) {
        let a = action.args
        let input: String
        if let id = a.elementId {
            let frame = hooks.elementFrame(id).map { "(\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height)))" } ?? "?"
            input = "element \(id) frame=\(frame)"
        } else {
            input = "norm (\(Int(a.x ?? a.fromX ?? -1)),\(Int(a.y ?? a.fromY ?? -1)))"
        }
        let region = mapper.displayBounds
        let elementFrame = a.elementId.flatMap(hooks.elementFrame)
        let sensitive = sensitiveApps.withLock { $0 }
        let log = self.log
        // Diagnostics only: the CGWindowList walk (0.2–3 ms) runs off the input path.
        Self.diagnostics.async {
            let under = Self.windowOwner(at: target)
            // AX hit test (≤50 ms timeout) runs here, after the input path has moved on: 0 ms added to the click.
            let ax = Self.axElement(at: target, sensitive: sensitive)
            Flight.rec("action", "pointer", [
                "tool": .string(action.tool.rawValue), "action_id": .string(action.actionId),
                "norm": a.elementId == nil ? .array([.of(a.x ?? a.fromX ?? a.points?.first?.first),
                                                     .of(a.y ?? a.fromY ?? a.points?.first?.last)]) : .null,
                "to_norm": a.toX != nil ? .array([.of(a.toX), .of(a.toY)]) : (a.points.map { .array(($0.last ?? []).map { .number($0) }) } ?? .null),
                "path_points": .of(a.points?.count), "element_id": .of(a.elementId),
                "element_frame": Flight.rect(elementFrame), "capture_region": Flight.rect(region),
                "global": Flight.point(target), "window_under": .string(under),
                "ax_role": .of(ax.role), "ax_subrole": .of(ax.subrole), "ax_label": .of(ax.label), "ax_app_pid": .of(ax.pid),
            ])
            log.notice("""
                \(action.tool.rawValue, privacy: .public) \(input, privacy: .public) region=(\(Int(region.minX)),\(Int(region.minY)) \
                \(Int(region.width))x\(Int(region.height))) → global (\(Int(target.x)),\(Int(target.y))) \
                under=\(under, privacy: .public)
                """)
        }
    }

    /// Role / subrole / label of the accessibility element under a global point (diagnostics only; never its value,
    /// so secure-field contents cannot leak). Nil fields when AX is not trusted or nothing answers within 50 ms.
    static func axElement(at point: CGPoint, sensitive: SensitiveAppBlocklist) -> (role: String?, subrole: String?, label: String?, pid: Int?) {
        guard AXIsProcessTrusted() else { return (nil, nil, nil, nil) }
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.05)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hit) == .success, let hit else {
            return (nil, nil, nil, nil)
        }
        AXUIElementSetMessagingTimeout(hit, 0.05)
        func string(_ attribute: String) -> String? {
            var value: AnyObject?
            guard AXUIElementCopyAttributeValue(hit, attribute as CFString, &value) == .success,
                  let text = value as? String, !text.isEmpty else { return nil }
            return text.count > 120 ? String(text.prefix(120)) + "…" : text
        }
        var pid: pid_t = 0
        AXUIElementGetPid(hit, &pid)
        let role = string(kAXRoleAttribute), subrole = string(kAXSubroleAttribute)
        let app = pid > 0 ? NSRunningApplication(processIdentifier: pid) : nil
        let blocked = app.map { sensitive.isBlocked(ownerName: $0.localizedName ?? "", bundleId: $0.bundleIdentifier) } ?? false
        let secure = role == "AXSecureTextField" || subrole == "AXSecureTextField"
        let label = blocked || secure ? nil : (string(kAXTitleAttribute) ?? string(kAXDescriptionAttribute) ?? string(kAXHelpAttribute))
        return (role, subrole, label, pid > 0 ? Int(pid) : nil)
    }

    /// Owner and bounds of the topmost normal window under a global point (diagnostics only).
    static func windowOwner(at point: CGPoint) -> String {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return "?"
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        for info in list {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                  (info[kCGWindowLayer as String] as? Int ?? 0) < 25,
                  let dict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict), bounds.contains(point) else { continue }
            let owner = info[kCGWindowOwnerName as String] as? String ?? "?"
            return "\(owner)(\(Int(bounds.minX)),\(Int(bounds.minY)) \(Int(bounds.width))x\(Int(bounds.height)))"
        }
        return "desktop"
    }

    // MARK: Occlusion guard (R3)

    /// Refuses the pointer action if another app's window now covers the observed app at `point`, or a raw point lands on
    /// another app's regular window with no `focus_app` earlier in the batch (A1 off-target). Never waits: if the
    /// prefetched window list is not ready by mouse-down the check is skipped, so click latency is unchanged.
    private func guardOcclusion(at point: CGPoint, viaElement: Bool, windows: WindowStackPrefetch, action: ActionSpec) throws {
        let (expected, focusedInBatch) = state.withLock { ($0.expectedBundleId, $0.focusedInBatch) }
        let verdict = OcclusionGuard.check(point: point, expectedBundleId: expected, viaElement: viaElement,
                                           focusedInBatch: focusedInBatch, stack: windows.ready,
                                           nowNs: MachClock.nowNs(), ownPID: ownPID)
        switch verdict {
        case .clear, .skipped(.noExpectedApp), .skipped(.expectedAppNotOnScreen):
            return
        case .skipped(let reason):
            Flight.rec("action", "occlusion.skipped", ["reason": .string(reason.rawValue), "tool": .string(action.tool.rawValue)])
        case .overlayIgnored(let overlay):
            Flight.rec("action", "occlusion.overlay_ignored", ["overlay": .string(overlay.ownerName), "layer": .of(overlay.layer),
                                                               "global": Flight.point(point)])
        case .occluded(let occluder):
            // Local diagnostics may name the occluder; the error sent to the daemon / model does not.
            log.error("""
                \(action.tool.rawValue, privacy: .public) refused: point (\(Int(point.x)),\(Int(point.y))) covered by \
                \(occluder.ownerName, privacy: .public) above \(expected ?? "?", privacy: .public)
                """)
            Flight.rec("action", "occluded", [
                "tool": .string(action.tool.rawValue), "action_id": .string(action.actionId), "global": Flight.point(point),
                "expected_bundle": .of(expected), "via_element": .bool(viaElement),
                "occluder": .string(occluder.ownerName), "occluder_bundle": .of(occluder.bundleId),
                "occluder_layer": .of(occluder.layer), "occluder_bounds": Flight.rect(occluder.bounds),
                "stack_age_ms": .of(Double(MachClock.nowNs() &- (windows.ready?.capturedAtNs ?? 0)) / 1_000_000),
            ])
            throw ExecutorError.occluded
        case .offTarget(let window):
            // The window owner stays in the local Flight log only; the daemon / model get `offTargetRefusal`.
            log.error("""
                \(action.tool.rawValue, privacy: .public) refused: raw point (\(Int(point.x)),\(Int(point.y))) off \
                \(expected ?? "?", privacy: .public), on \(window.ownerName, privacy: .public)
                """)
            Flight.rec("action", "off_target", [
                "tool": .string(action.tool.rawValue), "action_id": .string(action.actionId), "global": Flight.point(point),
                "norm": action.args.x == nil ? .null : .array([.of(action.args.x), .of(action.args.y)]),
                "expected_bundle": .of(expected), "via_element": .bool(viaElement), "raw": .bool(!viaElement),
                "window_owner": .string(window.ownerName), "window_bundle": .of(window.bundleId),
                "window_bounds": Flight.rect(window.bounds),
                "stack_age_ms": .of(Double(MachClock.nowNs() &- (windows.ready?.capturedAtNs ?? 0)) / 1_000_000),
            ])
            throw ExecutorError.offTarget
        }
    }

    // MARK: Pointer primitives

    private func currentCursor() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    /// Eased glide of the real pointer, emitting tagged mouseMoved events (also drives the overlay cursor).
    /// - Parameter waitForArrival: For a bare `mouse_move` in Fastest: return only once the WindowServer reports the
    ///   cursor at the target (≤10 ms). Clicks don't need it: their down/up are ordered after the move anyway.
    private func glide(to target: CGPoint, duration: TimeInterval, hooks: ExecutorHooks, waitForArrival: Bool = false) throws {
        guard duration > 0 else {
            // Fastest: warp with one real mouseMoved so hover/tracking areas still see the pointer arrive.
            try checkAbort()
            try post(mouseType: .mouseMoved, at: target, button: .left)
            hooks.cursorMoved(target)
            if waitForArrival {
                let deadline = MachClock.nowNs() + 10_000_000
                while MachClock.nowNs() < deadline {
                    let now = currentCursor()
                    if abs(now.x - target.x) <= 1.5, abs(now.y - target.y) <= 1.5 { break }
                    Thread.sleep(forTimeInterval: 0.0005)
                }
            }
            return
        }
        let start = currentCursor()
        hooks.syntheticPath(start, target)
        defer { hooks.syntheticPath(nil, nil) }
        let steps = max(2, Int(duration / 0.008))
        let stepDelay = duration / Double(steps)
        for point in TargetResolver.easedPath(from: start, to: target, steps: steps) {
            try checkAbort()
            try post(mouseType: .mouseMoved, at: point, button: .left)
            hooks.cursorMoved(point)
            if stepDelay > 0 { Thread.sleep(forTimeInterval: stepDelay) }
        }
    }

    private func click(at point: CGPoint, button: String, clicks: Int, modifiers: [String], pacing: ExecutionPacing,
                       hooks: ExecutorHooks, beforeDown: () throws -> Void = {}) throws {
        let flags = Self.cgFlags(modifiers.compactMap(KeyMap.modifier(named:)).reduce(into: KeyModifiers()) { $0.insert($1) })
        let (down, up, cgButton): (CGEventType, CGEventType, CGMouseButton) = {
            switch button.lowercased() {
            case "right": return (.rightMouseDown, .rightMouseUp, .right)
            case "middle": return (.otherMouseDown, .otherMouseUp, .center)
            default: return (.leftMouseDown, .leftMouseUp, .left)
            }
        }()
        // Hover settle, a short button hold and multi-click spacing well inside the double-click interval. Zero-gap
        // down/up pairs were occasionally dropped or not seen as a double-click; the holds come from ExecutionPacing.
        if pacing.clickHover > 0 { Thread.sleep(forTimeInterval: pacing.clickHover) }
        try beforeDown()
        hooks.clicked(point, button, clicks)
        for n in 1...clicks {
            try checkAbort()
            try post(mouseType: down, at: point, button: cgButton, clickState: n, flags: flags)
            Thread.sleep(forTimeInterval: pacing.clickHold)
            try post(mouseType: up, at: point, button: cgButton, clickState: n, flags: flags)
            if n < clicks { Thread.sleep(forTimeInterval: pacing.multiClickGap) }
        }
    }

    /// Positive `dy` scrolls content down (like a trackpad swipe up). |value| ≤ 25 is treated as lines, else pixels.
    private func scroll(dx: Double, dy: Double) throws {
        let usesLines = max(abs(dx), abs(dy)) <= 25
        let steps = usesLines ? max(1, Int(max(abs(dx), abs(dy)))) : 8
        let stepX = -dx / Double(steps)
        let stepY = -dy / Double(steps)
        var carryX = 0.0, carryY = 0.0
        for _ in 0..<steps {
            try checkAbort()
            carryX += stepX
            carryY += stepY
            let ix = Int32(carryX.rounded(.towardZero)), iy = Int32(carryY.rounded(.towardZero))
            carryX -= Double(ix)
            carryY -= Double(iy)
            guard let event = CGEvent(scrollWheelEvent2Source: source, units: usesLines ? .line : .pixel,
                                      wheelCount: 2, wheel1: iy, wheel2: ix, wheel3: 0) else { throw ExecutorError.eventCreationFailed }
            tagAndPost(event)
            Thread.sleep(forTimeInterval: 0.012)
        }
    }

    private func post(mouseType: CGEventType, at point: CGPoint, button: CGMouseButton, clickState: Int = 0, flags: CGEventFlags = []) throws {
        guard let event = CGEvent(mouseEventSource: source, mouseType: mouseType, mouseCursorPosition: point, mouseButton: button) else {
            throw ExecutorError.eventCreationFailed
        }
        if clickState > 0 { event.setIntegerValueField(.mouseEventClickState, value: Int64(clickState)) }
        if !flags.isEmpty { event.flags = flags }
        tagAndPost(event)
    }

    private func tagAndPost(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.magic)
        event.post(tap: .cghidEventTap)
        let now = MachClock.nowNs()
        lastInput.withLock { $0 = now }
    }

    // MARK: Reflex primitives (ReactiveTargetEngine)

    /// The batch path checks this per action; reflex primitives bypass `execute`, so they check it themselves.
    private func refuseIfProtectedFrontmost() throws {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        guard InputPolicy.isProtectedFrontmost(bundleId: front) else { return }
        Flight.rec("action", "refused.protected_ui", ["frontmost": .of(front), "path": .string("reflex")])
        throw ExecutorError.protectedUI(front ?? "?")
    }

    /// Zero-glide click: one mouseMoved, mouse-down, 4 ms hold, mouse-up. Returns the mouse-down post time (ns).
    /// The caller owns abort checks; this never sleeps longer than the hold.
    @discardableResult
    func reflexClick(at point: CGPoint, button: String = "left") throws -> UInt64 {
        try refuseIfProtectedFrontmost()
        let (down, up, cgButton): (CGEventType, CGEventType, CGMouseButton) = {
            switch button.lowercased() {
            case "right": return (.rightMouseDown, .rightMouseUp, .right)
            case "middle": return (.otherMouseDown, .otherMouseUp, .center)
            default: return (.leftMouseDown, .leftMouseUp, .left)
            }
        }()
        try post(mouseType: .mouseMoved, at: point, button: .left)
        try post(mouseType: down, at: point, button: cgButton, clickState: 1)
        let postedNs = lastInputNs
        Thread.sleep(forTimeInterval: 0.004)
        try post(mouseType: up, at: point, button: cgButton, clickState: 1)
        return postedNs
    }

    /// One chord with a 5 ms hold. Returns the key-down post time (ns).
    @discardableResult
    func reflexKey(_ chord: KeyChord) throws -> UInt64 {
        try refuseIfProtectedFrontmost()
        guard let keyCode = chord.keyCode,
              let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            throw ExecutorError.eventCreationFailed
        }
        let flags = Self.cgFlags(chord.modifiers)
        down.flags = flags
        up.flags = flags
        tagAndPost(down)
        let postedNs = lastInputNs
        Thread.sleep(forTimeInterval: 0.005)
        tagAndPost(up)
        return postedNs
    }

    // MARK: Keyboard primitives

    /// Posts one chord with explicit flags (exactly the chord's modifiers: nothing inherited from the session state)
    /// and a short key-down hold so apps that sample key state see it.
    private func keyChord(_ chord: KeyChord, hold: TimeInterval = 0.008) throws {
        guard let keyCode = chord.keyCode else { throw ExecutorError.missingArgument("non-modifier key") }
        let flags = Self.cgFlags(chord.modifiers)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            throw ExecutorError.eventCreationFailed
        }
        down.flags = flags
        up.flags = flags
        tagAndPost(down)
        try interruptibleSleep(hold)
        tagAndPost(up)
    }

    /// One real keystroke per character (KeyTyping): US-ANSI key code + Shift for ASCII, unicode-only otherwise, the
    /// character always attached as the event's unicode string. Flags are set explicitly on every event so a prior
    /// ⌘ shortcut can never leak into typed text. The old path sent 16-char unicode chunks with ~0 ms gaps, which
    /// Calendar and Messages dropped (live test: 27 chars "typed" in 10 ms, nothing arrived).
    private func typeText(_ text: String, pacing: ExecutionPacing) throws {
        for stroke in KeyTyping.strokes(for: text) {
            try checkAbort()
            let code = stroke.keyCode ?? KeyTyping.unicodeOnlyKeyCode
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else {
                throw ExecutorError.eventCreationFailed
            }
            let units = Array(stroke.text.utf16)
            let flags: CGEventFlags = stroke.shift ? .maskShift : []
            for event in [down, up] {
                event.flags = flags
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            }
            tagAndPost(down)
            try interruptibleSleep(pacing.keyHold)
            tagAndPost(up)
            try interruptibleSleep(pacing.keystrokeDelay)
        }
    }

    /// Clipboard paste for long strings, restoring the user's clipboard afterwards (SPEC §5.2A).
    private func paste(_ text: String) async throws {
        // Snapshot as plain (type, data) pairs so nothing non-Sendable crosses actors.
        let saved: [[(String, Data)]] = await MainActor.run {
            let pb = NSPasteboard.general
            let snapshot = (pb.pasteboardItems ?? []).map { item in
                item.types.compactMap { type in item.data(forType: type).map { (type.rawValue, $0) } }
            }
            pb.clearContents()
            pb.setString(text, forType: .string)
            return snapshot
        }
        defer {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 250_000_000)
                let pb = NSPasteboard.general
                pb.clearContents()
                let items = saved.map { entries -> NSPasteboardItem in
                    let item = NSPasteboardItem()
                    for (type, data) in entries { item.setData(data, forType: NSPasteboard.PasteboardType(type)) }
                    return item
                }
                if !items.isEmpty { pb.writeObjects(items) }
            }
        }
        try checkAbort()
        try keyChord(KeyChord(keyCode: 9, modifiers: .command)) // ⌘V
        try interruptibleSleep(0.12)
    }

    // MARK: Apps

    /// focus_app: resolve → open/activate via LaunchServices → wait (interruptibly) until frontmost.
    ///
    /// Root cause of the live "Calendar never opens" bug: for an already-running app this used
    /// `NSRunningApplication.activate()` and treated its Bool as success. Since macOS 14 (cooperative activation) that
    /// call returns false when the caller is a background app — OpenDive always is while acting — so every repeat
    /// `focus_app("Calendar")` threw `appNotFound` in ~25 ms. `NSWorkspace.openApplication(at:)` goes through
    /// LaunchServices like `open -a`, which launches *or* activates regardless of who is frontmost.
    private func focusApp(named name: String) async throws {
        let own = Bundle.main
        let ownName = own.object(forInfoDictionaryKey: "CFBundleName") as? String
        if SelfFocusPolicy.queryNamesSelf(name, ownName: ownName, ownBundleId: own.bundleIdentifier) {
            Flight.rec("action", "focus_app.self_refused", ["name": .string(name), "stage": "query"])
            throw ExecutorError.selfFocus
        }
        let resolved = await resolveApplication(named: name)
        guard let resolved else {
            log.error("focus_app \"\(name, privacy: .public)\": no app found (candidates: \(AppNameResolver.candidateNames(for: name).joined(separator: " | "), privacy: .public))")
            Flight.rec("action", "focus_app.not_found", ["name": .string(name), "candidates": .of(AppNameResolver.candidateNames(for: name))])
            throw ExecutorError.appNotFound(name)
        }
        // Never openApplication on our own bundle: AppKit would deliver a reopen event and toggle the session off.
        if SelfFocusPolicy.resolvedIsSelf(bundleId: Bundle(url: resolved.url)?.bundleIdentifier, path: resolved.url.path,
                                          ownBundleId: own.bundleIdentifier, ownPath: own.bundlePath) {
            Flight.rec("action", "focus_app.self_refused", ["name": .string(name), "stage": "resolved", "path": .string(resolved.url.path)])
            throw ExecutorError.selfFocus
        }
        log.notice("focus_app \"\(name, privacy: .public)\" → \(resolved.url.path, privacy: .public) via \(resolved.via, privacy: .public)")
        let focusStarted = Date()
        Flight.rec("action", "focus_app.resolved", ["name": .string(name), "path": .string(resolved.url.path), "via": .string(resolved.via)])

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let openError: Error? = await withCheckedContinuation { continuation in
            NSWorkspace.shared.openApplication(at: resolved.url, configuration: config) { _, error in
                continuation.resume(returning: error)
            }
        }
        if let openError {
            log.error("focus_app \"\(name, privacy: .public)\": open failed: \(openError.localizedDescription, privacy: .public)")
            Flight.rec("action", "focus_app.open_failed", ["name": .string(name), "error": .string(openError.localizedDescription)])
            throw ExecutorError.openFailed(name, openError.localizedDescription)
        }

        let bundleId = Bundle(url: resolved.url)?.bundleIdentifier?.lowercased()
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            try checkAbort()
            let front = await MainActor.run { NSWorkspace.shared.frontmostApplication }
            if let bundleId, front?.bundleIdentifier?.lowercased() == bundleId {
                state.withLock { $0.expectedBundleId = bundleId }
                log.notice("focus_app \"\(name, privacy: .public)\": frontmost")
                Flight.rec("action", "focus_app.frontmost", ["name": .string(name),
                                                             "elapsed_ms": .of(Int(Date().timeIntervalSince(focusStarted) * 1000))])
                return
            }
            try interruptibleSleep(0.05)
        }
        // LaunchServices accepted the open (the app is launching or running); a slow cold launch is not an error.
        let front = await MainActor.run { NSWorkspace.shared.frontmostApplication?.localizedName ?? "?" }
        log.warning("focus_app \"\(name, privacy: .public)\": opened but not frontmost after 5 s (frontmost: \(front, privacy: .public))")
        Flight.rec("action", "focus_app.not_frontmost", ["name": .string(name), "frontmost": .string(front)])
    }

    private struct ResolvedApp {
        let url: URL
        let via: String
    }

    /// Running app (name/bundle id) → bundle id via LaunchServices → app folders (case-insensitive) → Spotlight.
    private func resolveApplication(named name: String) async -> ResolvedApp? {
        let quick: ResolvedApp? = await MainActor.run {
            if let running = NSWorkspace.shared.runningApplications.first(where: {
                $0.activationPolicy == .regular
                    && AppNameResolver.matches(localizedName: $0.localizedName, bundleIdentifier: $0.bundleIdentifier, query: name)
            }), let url = running.bundleURL {
                return ResolvedApp(url: url, via: "running app")
            }
            if AppNameResolver.looksLikeBundleIdentifier(name),
               let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) {
                return ResolvedApp(url: url, via: "bundle id")
            }
            return nil
        }
        if let quick { return quick }
        if let url = AppNameResolver.resolve(name) { return ResolvedApp(url: url, via: "app folders") }
        for candidate in AppNameResolver.candidateNames(for: name) {
            if let url = Self.spotlightApplication(named: candidate) { return ResolvedApp(url: url, via: "spotlight") }
        }
        return nil
    }

    /// Last resort for apps outside the standard folders (Setapp, nested installs). Bounded to ~1.5 s.
    private static func spotlightApplication(named name: String) -> URL? {
        let escaped = name.replacingOccurrences(of: "\\", with: "").replacingOccurrences(of: "'", with: "")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        process.arguments = ["kMDItemContentType == 'com.apple.application-bundle' && kMDItemDisplayName == '\(escaped)'c"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let deadline = Date().addingTimeInterval(1.5)
        while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        if process.isRunning { process.terminate(); return nil }
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return output.split(separator: "\n").first.map { URL(fileURLWithPath: String($0)) }
    }

    // MARK: Helpers

    private func checkAbort() throws {
        if isAborted { throw ExecutorError.aborted }
    }

    /// Sleeps in 5 ms slices so aborts land within one slice.
    private func interruptibleSleep(_ seconds: TimeInterval) throws {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            try checkAbort()
            Thread.sleep(forTimeInterval: min(0.005, max(0, deadline.timeIntervalSinceNow)))
        }
        try checkAbort()
    }

    static func cgFlags(_ modifiers: KeyModifiers) -> CGEventFlags {
        CGEventFlags(rawValue: modifiers.rawValue)
    }
}

/// Reads the window stack on a background thread the moment a pointer action starts. `ready` never blocks.
final class WindowStackPrefetch: @unchecked Sendable {
    private static let queue = DispatchQueue(label: "com.opendive.executor.windowstack", qos: .userInteractive)
    private let result = OSAllocatedUnfairLock<WindowStackSnapshot?>(initialState: nil)

    static func start() -> WindowStackPrefetch {
        let prefetch = WindowStackPrefetch()
        queue.async {
            let stack = WindowInventory.stack() // outside the lock: `ready` must never wait on the window server
            prefetch.result.withLock { $0 = stack }
        }
        return prefetch
    }

    var ready: WindowStackSnapshot? { result.withLock { $0 } }
}
