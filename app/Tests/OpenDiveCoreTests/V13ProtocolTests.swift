// ABOUTME: Batch 2 (IPC v1.3) tests: turn.outcome → caption/orb, introspect codecs, menu shortcut/filter, Vision geometry,
// ABOUTME: scoped ids, native command args, mouse_path planning + stuck-key-proof cleanup, and real-daemon strict validation.

import CoreGraphics
import Foundation
import XCTest
@testable import OpenDiveCore

// MARK: - turn.outcome

final class TurnOutcomeTests: XCTestCase {
    let id = "6f1c2b8a-3d4e-4f5a-8b6c-7d8e9f0a1b2c"

    func outcome(_ status: String, _ code: String, _ message: String = "", completed: [String] = [], remaining: [String] = [],
                 retryable: Bool = false) -> TurnOutcomePayload {
        TurnOutcomePayload(turnId: id, status: status, code: code, message: message, completed: completed, remaining: remaining,
                           retryable: retryable, actions: 18, elapsedMs: 14268)
    }

    func testDecodesTheContractExampleAndToleratesMissingOrNewFields() throws {
        let line = #"{"type":"turn.outcome","id":"x","ts":1,"payload":{"turn_id":"6f1c2b8a-3d4e-4f5a-8b6c-7d8e9f0a1b2c","status":"partial","code":"action_limit","message":"The clock face is ready, but I couldn't finish both hands.","completed":["Clock face"],"remaining":["Two hands"],"retryable":true,"actions":18,"elapsed_ms":14268,"future":1}}"#
        let p = try EnvelopeCodec.payload(TurnOutcomePayload.self, from: line)
        XCTAssertEqual(p.statusValue, .partial)
        XCTAssertEqual(p.code, "action_limit")
        XCTAssertEqual(p.completed, ["Clock face"])
        XCTAssertEqual(p.elapsedMs, 14268)
        let minimal = #"{"type":"turn.outcome","id":"x","ts":1,"payload":{"turn_id":"t","status":"escalated"}}"#
        let m = try EnvelopeCodec.payload(TurnOutcomePayload.self, from: minimal)
        XCTAssertNil(m.statusValue, "unknown status still decodes")
        XCTAssertEqual(m.code, "ok")
    }

    func testEveryStatusMapsToACueAndTheDaemonMessageWins() {
        let rows: [(TurnOutcomePayload, Bool, TurnEndSeverity?, String?)] = [
            (outcome("completed", "ok", "Built the clock."), true, nil, nil),
            (outcome("completed", "ok", "Built the clock."), false, .info, "Built the clock."),
            (outcome("completed", "ok"), false, .info, "Done."),
            (outcome("needs_input", "needs_input", "Analog or digital?"), true, .question, "Analog or digital?"),
            (outcome("partial", "action_limit", "Face done, hands left."), true, .stopped, "Face done, hands left."),
            (outcome("blocked", "off_target_limit", "Clicks kept missing Freeform."), true, .stopped, "Clicks kept missing Freeform."),
            (outcome("failed", "network_error", "OpenRouter timed out."), true, .error, "OpenRouter timed out."),
            (outcome("failed", "model_error"), false, .error, TurnEndReason.modelError.fallbackText),
            (outcome("cancelled", "user_override", "Stopped."), true, .stopped, "Stopped."),
            (outcome("interrupted", "barge_in", ""), true, .stopped, TurnEndReason.bargeIn.fallbackText),
            (outcome("blocked", "spend_cap", ""), false, .stopped, TurnEndReason.spendCap.fallbackText),
        ]
        for (o, tts, severity, text) in rows {
            let notice = TurnEndNotice.make(outcome: o, ttsEnabled: tts)
            XCTAssertEqual(notice?.severity, severity, "\(o.status)/\(o.code) tts=\(tts)")
            XCTAssertEqual(notice?.text, text, "\(o.status)/\(o.code)")
            if severity != nil { XCTAssertEqual(notice?.status, o.statusValue) }
        }
    }

    func testPartialSummaryAndRetryHints() {
        let partial = TurnEndNotice.make(outcome: outcome("partial", "action_limit", "Face done.", completed: ["Clock face"],
                                                          remaining: ["Hour hand", "Minute hand"], retryable: true), ttsEnabled: true)
        XCTAssertEqual(partial?.hint, "Done: Clock face · Left: Hour hand, Minute hand  Say \u{201C}continue\u{201D} to finish.")
        let many = TurnEndNotice.make(outcome: outcome("partial", "no_progress", "x", completed: ["a", "b", "c", "d", "e"]),
                                      ttsEnabled: true)
        XCTAssertEqual(many?.hint, "Done: a, b, c +2")
        let failed = TurnEndNotice.make(outcome: outcome("failed", "network_error", "x", retryable: true), ttsEnabled: true)
        XCTAssertEqual(failed?.hint, "Say it again to retry.")
        let blocked = TurnEndNotice.make(outcome: outcome("blocked", "off_target_limit", "x"), ttsEnabled: true)
        XCTAssertEqual(blocked?.hint, TurnEndReason.offTargetLimit.hint)
        let interrupted = TurnEndNotice.make(outcome: outcome("interrupted", "barge_in", "x"), ttsEnabled: true)
        XCTAssertEqual(interrupted?.hold, TurnEndNotice.bargeInHoldSeconds)
        XCTAssertNil(TurnEndNotice.make(outcome: outcome("needs_input", "needs_input", "?"), ttsEnabled: true)?.hold)
    }

    func testCaptionAndOrbCarryTheStatus() {
        var tracker = VoiceCaptionTracker()
        let t0 = Date(timeIntervalSinceReferenceDate: 1000)
        tracker.observeTurnEnd(TurnEndNotice.make(outcome: outcome("blocked", "loop_detected", "Kept repeating."), ttsEnabled: true), at: t0)
        let caption = tracker.caption(at: t0, state: .listening)
        XCTAssertEqual(caption, .stopped(reason: .loopDetected, text: "Kept repeating.", hint: TurnEndReason.loopDetected.hint, status: .blocked))
        XCTAssertEqual(caption.turnEndSeverity, .stopped)
        XCTAssertEqual(OrbMood.resolve(state: .listening, speaking: false, reflexActive: false, turnEnd: caption.turnEndSeverity), .stopped)
        tracker.observeTurnEnd(TurnEndNotice.make(outcome: outcome("failed", "missing_frame"), ttsEnabled: true), at: t0)
        XCTAssertEqual(tracker.caption(at: t0, state: .listening).turnEndSeverity, .error)
    }

    func testBackendDisconnectOutranksEverythingButMicFailure() {
        var tracker = VoiceCaptionTracker()
        let t0 = Date(timeIntervalSinceReferenceDate: 1000)
        tracker.observeTurnEnd(TurnEndNotice.make(outcome: outcome("needs_input", "needs_input", "?"), ttsEnabled: true), at: t0)
        tracker.backendDown = "OpenDive backend disconnected — reconnecting…"
        XCTAssertEqual(tracker.caption(at: t0, state: .thinking), .backendDown("OpenDive backend disconnected — reconnecting…"))
        XCTAssertEqual(tracker.caption(at: t0, state: .thinking).turnEndSeverity, .error)
        XCTAssertFalse(VoiceCaption.backendDown("x").isTurnEndNotice, "not dismissable")
        tracker.backendDown = nil
        XCTAssertEqual(tracker.caption(at: t0, state: .listening), .needsYou("?"), "the question comes back after reconnect")
        tracker.micFailed("Mic unavailable — x")
        tracker.backendDown = "down"
        XCTAssertEqual(tracker.caption(at: t0, state: .listening), .micUnavailable("Mic unavailable — x"))
    }
}

// MARK: - introspect codecs

final class IntrospectCodecTests: XCTestCase {
    func testDecodesWhatDiscoverySends() throws {
        // discovery.py: request_id, kind + model_dump(exclude_none) of the tool args over {depth, all_roles, max_items}.
        let line = #"{"type":"introspect.request","id":"x","ts":1,"payload":{"request_id":"6f1c2b8a-3d4e-4f5a-8b6c-7d8e9f0a1b2c","kind":"menu_bar","depth":5,"all_roles":true,"max_items":40,"query":"shape","path_prefix":["Insert"]}}"#
        let p = try EnvelopeCodec.payload(IntrospectRequestPayload.self, from: line)
        XCTAssertEqual(p.kind, .menuBar)
        XCTAssertEqual(p.pathPrefix, ["Insert"])
        XCTAssertEqual(p.clampedMaxItems, 40)
        XCTAssertEqual(p.budget, 0.25)
        let ocr = IntrospectRequestPayload(requestId: "r", kind: .visualOcr, roi: [100, 200, 600, 700], depth: 9, maxItems: 900)
        XCTAssertEqual(ocr.budget, 0.4)
        XCTAssertEqual(ocr.normalizedROI?.array, [100, 200, 600, 700])
        XCTAssertEqual(ocr.clampedDepth, 6)
        XCTAssertEqual(ocr.clampedMaxItems, 200)
        XCTAssertEqual(IntrospectRequestPayload(requestId: "r", kind: .axSubtree).budget, 0.15)
        XCTAssertNil(IntrospectRequestPayload(requestId: "r", kind: .axSubtree, roi: [0, 0, 1000, 1000]).normalizedROI, "full = none")
        XCTAssertNil(IntrospectRequestPayload(requestId: "r", kind: .axSubtree, roi: [5, 5]).normalizedROI)
    }

    func testResultEncodesTheContractShape() throws {
        let app = FrontmostAppInfo(name: "Freeform", bundleId: "com.apple.freeform", windowTitle: "Untitled 4")
        let item: JSONValue = .object(["id": .string("m1"), "path": .array([.string("Insert"), .string("Shape"), .string("Oval")]),
                                       "enabled": .bool(true), "marked": .bool(false), "shortcut": .null])
        let result = IntrospectResultPayload(requestId: "r1", kind: .menuBar, status: .ok, app: app, complete: true, elapsedMs: 28.44,
                                             items: [item])
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(result), encoding: .utf8))
        for fragment in [#""request_id":"r1""#, #""kind":"menu_bar""#, #""status":"ok""#, #""complete":true"#, #""elapsed_ms":28.4"#,
                         #""error":null"#, #""bundle_id":"com.apple.freeform""#, #""shortcut":null"#] {
            XCTAssertTrue(json.contains(fragment), "\(fragment) missing in \(json)")
        }
        let failure = IntrospectResultPayload.failure(IntrospectRequestPayload(requestId: "r2", kind: .visualOcr), app: nil,
                                                      elapsedMs: 3, error: "no frame has been sent yet")
        XCTAssertEqual(failure.status, .error)
        XCTAssertFalse(failure.complete)
        XCTAssertTrue(failure.items.isEmpty)
    }
}

// MARK: - menu shortcuts and filtering

final class MenuIntrospectionTests: XCTestCase {
    func testShortcutRendering() {
        XCTAssertEqual(MenuShortcut.format(cmdChar: "g", modifiers: MenuShortcut.optionBit, virtualKey: nil, glyph: nil), "⌥⌘G")
        XCTAssertEqual(MenuShortcut.format(cmdChar: "N", modifiers: 0, virtualKey: nil, glyph: nil), "⌘N")
        XCTAssertEqual(MenuShortcut.format(cmdChar: "Z", modifiers: MenuShortcut.shiftBit, virtualKey: nil, glyph: nil), "⇧⌘Z")
        XCTAssertEqual(MenuShortcut.format(cmdChar: "f", modifiers: MenuShortcut.controlBit, virtualKey: nil, glyph: nil), "⌃⌘F")
        XCTAssertEqual(MenuShortcut.format(cmdChar: "f", modifiers: MenuShortcut.controlBit | MenuShortcut.noCommandBit,
                                           virtualKey: nil, glyph: nil), "⌃F")
        XCTAssertEqual(MenuShortcut.format(cmdChar: nil, modifiers: 0, virtualKey: nil, glyph: 23), "⌘⌫")
        XCTAssertEqual(MenuShortcut.format(cmdChar: "\u{F702}", modifiers: MenuShortcut.optionBit, virtualKey: nil, glyph: nil), "⌥⌘←")
        XCTAssertEqual(MenuShortcut.format(cmdChar: "\u{F704}", modifiers: MenuShortcut.noCommandBit, virtualKey: nil, glyph: nil), "F1")
        XCTAssertEqual(MenuShortcut.format(cmdChar: nil, modifiers: MenuShortcut.noCommandBit, virtualKey: 122, glyph: nil), "F1")
        XCTAssertEqual(MenuShortcut.format(cmdChar: " ", modifiers: MenuShortcut.controlBit, virtualKey: nil, glyph: nil), "⌃⌘Space")
        XCTAssertNil(MenuShortcut.format(cmdChar: nil, modifiers: 0, virtualKey: nil, glyph: nil), "no key, no shortcut")
        XCTAssertNil(MenuShortcut.format(cmdChar: "", modifiers: 0, virtualKey: nil, glyph: 0))
    }

    let entries = [
        MenuEntry(path: ["File", "New Board"], enabled: true, marked: false, shortcut: "⌘N"),
        MenuEntry(path: ["Insert", "Shape", "Oval"], enabled: true, marked: false, shortcut: nil),
        MenuEntry(path: ["Insert", "Shape", "Rectangle"], enabled: true, marked: false, shortcut: nil),
        MenuEntry(path: ["Insert", "Sticky Note"], enabled: false, marked: false, shortcut: "⌥⌘S"),
        MenuEntry(path: ["View", "Show Grid"], enabled: true, marked: true, shortcut: nil),
        MenuEntry(path: ["File", "Export as PDF..."], enabled: true, marked: false, shortcut: nil),
    ]

    func testPrefixQueryAndCap() {
        XCTAssertEqual(MenuMatch.select(entries, prefix: ["insert"], query: nil, maxItems: 40).items.count, 3)
        XCTAssertEqual(MenuMatch.select(entries, prefix: ["Insert", "Shape"], query: "oval", maxItems: 40).items.map(\.path.last),
                       ["Oval"])
        XCTAssertEqual(MenuMatch.select(entries, prefix: nil, query: "SHAPE", maxItems: 40).items.count, 2, "segment match")
        XCTAssertEqual(MenuMatch.select(entries, prefix: nil, query: "insert sticky", maxItems: 40).items.count, 1, "joined path")
        let capped = MenuMatch.select(entries, prefix: nil, query: nil, maxItems: 2)
        XCTAssertEqual(capped.items.count, 2)
        XCTAssertTrue(capped.truncated)
        XCTAssertTrue(MenuMatch.mayContain(["Insert"], prefix: ["Insert", "Shape"]))
        XCTAssertFalse(MenuMatch.mayContain(["File"], prefix: ["Insert"]))
        XCTAssertEqual(MenuMatch.find(["file", "export as pdf…"], in: entries)?.path.last, "Export as PDF...", "… == ...")
        XCTAssertNil(MenuMatch.find(["Insert", "Shape"], in: entries), "a submenu is not an item")
    }
}

// MARK: - Vision geometry, scoped ids, AX values

final class IntrospectionGeometryTests: XCTestCase {
    func testVisionBoxToViewportOnWholeFrameAndROI() {
        // Bottom-left normalized → top-left 0..1000.
        XCTAssertEqual(VisionGeometry.viewportBounds(CGRect(x: 0.485, y: 0.66, width: 0.03, height: 0.03), roi: nil), [485, 310, 515, 340])
        let roi = NormalizedROI([200, 100, 600, 500])!
        XCTAssertEqual(VisionGeometry.viewportBounds(CGRect(x: 0, y: 0, width: 1, height: 1), roi: roi), [200, 100, 600, 500])
        XCTAssertEqual(VisionGeometry.viewportBounds(CGRect(x: 0.5, y: 0.75, width: 0.25, height: 0.25), roi: roi), [400, 100, 500, 200])
        // Degenerate boxes still have area; out-of-range clamps.
        XCTAssertEqual(VisionGeometry.viewportBounds(CGRect(x: 1.2, y: -0.1, width: 0, height: 0), roi: nil), [1000, 1000, 1001, 1001].map { min($0, 1001) })
    }

    func testPixelCropAndAccuracyChoice() {
        let roi = NormalizedROI([250, 250, 750, 750])!
        XCTAssertEqual(VisionGeometry.pixelRect(roi, imageSize: CGSize(width: 1024, height: 576)), CGRect(x: 256, y: 144, width: 512, height: 288))
        XCTAssertTrue(VisionGeometry.prefersAccurate(roi), "25% of the frame")
        XCTAssertFalse(VisionGeometry.prefersAccurate(nil))
        XCTAssertFalse(VisionGeometry.prefersAccurate(NormalizedROI([0, 0, 900, 900])))
        XCTAssertTrue(VisionGeometry.overlaps([0, 0, 10, 10], [5, 5, 20, 20]))
        XCTAssertFalse(VisionGeometry.overlaps([0, 0, 10, 10], [10, 0, 20, 10]), "touching edges do not overlap")
    }

    func testScopedIdsAreBoundToOneAppAndGeneration() {
        var table = ScopedHandleTable<String>(prefix: "x")
        table.reset(pid: 42)
        XCTAssertEqual(table.insert("button"), "x1")
        XCTAssertEqual(table.insert("slider"), "x2")
        XCTAssertEqual(table.lookup("x2", pid: 42), "slider")
        XCTAssertNil(table.lookup("x2", pid: 43), "another app never resolves")
        XCTAssertNil(table.lookup("x2", pid: nil))
        let generation = table.generation
        table.reset(pid: 42)
        XCTAssertNil(table.lookup("x1", pid: 42), "new window/request invalidates old ids")
        XCTAssertEqual(table.generation, generation + 1)
        XCTAssertEqual(table.insert("again"), "x1")
    }

    func testAXValuesAndActions() {
        XCTAssertEqual(AXValueText.describe(true as NSNumber), .bool(true))
        XCTAssertEqual(AXValueText.describe(NSNumber(value: 0.4567)), .number(0.457))
        XCTAssertEqual(AXValueText.describe(NSNumber(value: 1)), .number(1), "integers are numbers, not booleans")
        XCTAssertEqual(AXValueText.describe("  Untitled  "), .string("Untitled"))
        XCTAssertNil(AXValueText.describe("   "))
        XCTAssertNil(AXValueText.describe(CGPoint.zero))
        guard case .string(let long)? = AXValueText.describe(String(repeating: "a", count: 500)) else { return XCTFail() }
        XCTAssertEqual(long.count, AXValueText.maxLength + 1)
        XCTAssertTrue(AXValueText.isSecure(role: "AXSecureTextField", subrole: nil))
        XCTAssertTrue(AXValueText.isSecure(role: "AXTextField", subrole: "AXSecureTextField"))
        XCTAssertFalse(AXValueText.isSecure(role: "AXTextField", subrole: nil))
        XCTAssertEqual(NativeAXAction.allCases.map(\.axName), ["AXPress", "AXShowMenu", "AXConfirm", "AXIncrement", "AXDecrement", nil])
        XCTAssertEqual(NativeAXAction(rawValue: "show_menu"), .showMenu)
        XCTAssertNil(NativeAXAction(rawValue: "click"))
    }
}

// MARK: - Native command args, mouse_path

final class NativeCommandTests: XCTestCase {
    func decode(_ actions: String) throws -> ActionExecutePayload {
        try EnvelopeCodec.payload(ActionExecutePayload.self, from: """
        {"type":"action.execute","id":"x","ts":1,"payload":{"batch_id":"b","speed":"normal","stop_on_ui_change":true,"actions":[\(actions)]}}
        """)
    }

    func testNativeToolsDecodeFromTheDaemonWire() throws {
        // tools.py wire_args(): model_dump(exclude_none) minus reason/risk_level; points are ints.
        let p = try decode("""
        {"action_id":"a1","tool":"menu_select","args":{"path":["Insert","Shape","Oval"]}},
        {"action_id":"a2","tool":"menu_select","args":{"menu_id":"m7"}},
        {"action_id":"a3","tool":"ax_action","args":{"element_id":"x3","action":"set_value","value":"42"}},
        {"action_id":"a4","tool":"mouse_path","args":{"points":[[500,500],[560,440],[600,500]],"duration_ms":320,"modifiers":["shift"]}}
        """)
        XCTAssertEqual(p.actions.map(\.tool), [.menuSelect, .menuSelect, .axAction, .mousePath])
        XCTAssertEqual(p.actions[0].args.path, ["Insert", "Shape", "Oval"])
        XCTAssertEqual(p.actions[1].args.menuId, "m7")
        XCTAssertEqual(p.actions[2].args.action, "set_value")
        XCTAssertEqual(p.actions[2].args.value, "42")
        XCTAssertEqual(p.actions[3].args.points?.count, 3)
        XCTAssertTrue(p.actions.allSatisfy { $0.tool.isNative })
        XCTAssertFalse(ActionTool.mouseClick.isNative)
        XCTAssertEqual(WorkingStatus.label(for: p.actions[0]), "Choosing Oval…")
        XCTAssertEqual(WorkingStatus.label(for: p.actions[3]), "Drawing…")
        XCTAssertTrue(ActionLogFormatter.summary(p.actions[2]).contains("value=<2 chars>"), "values are never logged verbatim")
    }

    func testMousePathValidationAndDuration() throws {
        XCTAssertEqual(try MousePathPlan.validate(points: [[0, 0], [1000, 1000]], modifiers: ["cmd", "Shift"]).count, 2)
        XCTAssertThrowsError(try MousePathPlan.validate(points: [[1, 1]], modifiers: nil)) {
            XCTAssertEqual($0 as? MousePathPlan.ValidationError, .pointCount(1))
        }
        XCTAssertThrowsError(try MousePathPlan.validate(points: Array(repeating: [1, 1], count: 513), modifiers: nil))
        XCTAssertThrowsError(try MousePathPlan.validate(points: [[1, 1], [2]], modifiers: nil)) {
            XCTAssertEqual($0 as? MousePathPlan.ValidationError, .malformedPoint(1))
        }
        XCTAssertThrowsError(try MousePathPlan.validate(points: [[1, 1], [1001, 0]], modifiers: nil)) {
            XCTAssertEqual($0 as? MousePathPlan.ValidationError, .outOfRange(1))
        }
        XCTAssertThrowsError(try MousePathPlan.validate(points: [[1, 1], [2, 2]], modifiers: ["fn"])) {
            XCTAssertEqual($0 as? MousePathPlan.ValidationError, .modifier("fn"))
        }
        XCTAssertEqual(MousePathPlan.duration(ms: nil), 0.35)
        XCTAssertEqual(MousePathPlan.duration(ms: 0), 0.04)
        XCTAssertEqual(MousePathPlan.duration(ms: 10_000), 4)
    }

    func testSamplesHitEveryVertexAtConstantSpeed() {
        let points = [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0), CGPoint(x: 100, y: 300), CGPoint(x: 100, y: 300)]
        let samples = MousePathPlan.samples(points, duration: 0.32, interval: 0.008)
        XCTAssertEqual(samples.count, 40)
        XCTAssertEqual(samples.last, CGPoint(x: 100, y: 300))
        XCTAssertTrue(samples.contains(CGPoint(x: 100, y: 0)), "corner vertex is hit exactly")
        XCTAssertEqual(samples.filter { $0.y == 0 }.count, 10, "100 of 400 px → 10 of 40 samples")
        XCTAssertEqual(MousePathPlan.samples([CGPoint(x: 5, y: 5), CGPoint(x: 5, y: 5)], duration: 1), [CGPoint(x: 5, y: 5)])
        XCTAssertEqual(MousePathPlan.samples([CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 1)], duration: 0).count, 1, "≥ 1 per segment")
    }

    struct Abort: Error {}

    func testDriverHoldsModifiersAndReleasesInReverse() throws {
        var events: [MousePathDriver.Event] = []
        let a = CGPoint(x: 1, y: 1), b = CGPoint(x: 2, y: 2)
        try MousePathDriver.run(start: a, samples: [b], modifiers: ["cmd", "shift"], interval: 0, post: { events.append($0) },
                                checkAbort: {}, sleep: { _ in }, cursor: { b })
        let both: KeyModifiers = [.shift, .command]
        XCTAssertEqual(events, [.keyDown(56, [.shift]), .keyDown(55, both), .moved(a, both), .mouseDown(a, both),
                                .dragged(b, delta: CGVector(dx: 1, dy: 1), both), .mouseUp(b, both),
                                .keyUp(55, [.shift]), .keyUp(56, [])])
    }

    func testAbortMidDragNeverLeavesTheButtonOrKeysDown() {
        var events: [MousePathDriver.Event] = []
        var checks = 0
        let cursor = CGPoint(x: 9, y: 9)
        XCTAssertThrowsError(try MousePathDriver.run(
            start: .zero, samples: [CGPoint(x: 1, y: 0), CGPoint(x: 2, y: 0), CGPoint(x: 3, y: 0)], modifiers: ["opt"], interval: 0,
            post: { events.append($0) }, checkAbort: { checks += 1; if checks == 3 { throw Abort() } }, sleep: { _ in },
            cursor: { cursor }))
        XCTAssertEqual(events.suffix(2), [.mouseUp(cursor, [.option]), .keyUp(58, [])])
        XCTAssertEqual(events.filter { if case .dragged = $0 { return true }; return false }.count, 0,
                       "checks: before moved, before down, then abort before the first dragged")
    }

    func testFailureWhilePressingModifiersReleasesOnlyWhatWasPressed() {
        var events: [MousePathDriver.Event] = []
        XCTAssertThrowsError(try MousePathDriver.run(
            start: .zero, samples: [CGPoint(x: 1, y: 1)], modifiers: ["ctrl", "cmd"], interval: 0,
            post: { event in
                if case .keyDown(55, _) = event { throw Abort() }
                events.append(event)
            }, checkAbort: {}, sleep: { _ in }, cursor: { .zero }))
        XCTAssertEqual(events, [.keyDown(59, [.control]), .keyUp(59, [])], "no mouse events; ctrl released")
    }

    func testCapabilitiesAdvertiseV13() {
        XCTAssertTrue(Set(Capability.all).isSuperset(of: ["turn_outcomes", "app_introspection", "native_commands"]))
    }
}

// MARK: - Real daemon strict validation (skipped without uv/daemon)

final class V13WireDaemonTests: XCTestCase {
    private static let daemonDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("daemon")

    /// Validates app → daemon lines with protocol.parse, and emits daemon-encoded v1.3 messages (protocol.encode).
    private static let script = #"""
import json, sys
from opendive_daemon import protocol as P
from opendive_daemon import tools as T
validated = []
for line in sys.stdin.read().splitlines():
    if not line.strip():
        continue
    try:
        kind, payload = P.parse(line)
        validated.append({"ok": True, "type": kind})
    except Exception as e:
        validated.append({"ok": False, "error": str(e).splitlines()[0][:200]})
uid = "6f1c2b8a-3d4e-4f5a-8b6c-7d8e9f0a1b2c"
outgoing = [
    P.encode("turn.outcome", turn_id=uid, status="partial", code="action_limit", message="Face done.",
             completed=["Clock face"], remaining=["Two hands"], retryable=True, actions=18, elapsed_ms=14268),
    P.encode("introspect.request", request_id=uid, kind="menu_bar", query="shape", path_prefix=["Insert"],
             depth=5, all_roles=True, max_items=40),
    P.encode("introspect.request", request_id=uid, kind="visual_ocr", roi=[100, 100, 900, 900], depth=5, all_roles=True, max_items=40),
]
actions = []
for name, args in [("menu_select", {"path": ["Insert", "Shape", "Oval"], "reason": "r"}), ("menu_select", {"menu_id": "m7", "reason": "r"}),
                   ("ax_action", {"element_id": "x3", "action": "set_value", "value": "42", "reason": "r"}),
                   ("mouse_path", {"points": [[500, 500], [560, 440]], "duration_ms": 320, "modifiers": ["shift"], "reason": "r"})]:
    actions.append({"action_id": uid, "tool": name, "args": T.NATIVE[name].model_validate(args).wire_args()})
outgoing.append(P.encode("action.execute", batch_id=uid, speed="normal", stop_on_ui_change=True, actions=actions))
print(json.dumps({"validated": validated, "outgoing": outgoing}))
"""#

    private func runDaemon(_ lines: [String]) throws -> [String: Any] {
        guard ProcessInfo.processInfo.environment["OPENDIVE_SKIP_DAEMON_WIRE"] == nil else { throw XCTSkip("OPENDIVE_SKIP_DAEMON_WIRE set") }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        guard let uv = ["/opt/homebrew/bin/uv", "/usr/local/bin/uv", "\(home)/.local/bin/uv", "\(home)/.cargo/bin/uv"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { throw XCTSkip("uv not installed") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: uv)
        process.arguments = ["run", "--offline", "--project", Self.daemonDir.path, "python", "-c", Self.script]
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "OPENROUTER_API_KEY")
        process.environment = env
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        stdin.fileHandleForWriting.write(Data(lines.joined(separator: "\n").utf8))
        try stdin.fileHandleForWriting.close()
        let out = stdout.fileHandleForReading.readDataToEndOfFile()
        let err = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw XCTSkip("daemon env unavailable (exit \(process.terminationStatus)): \(String(decoding: err.suffix(300), as: UTF8.self))")
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: out) as? [String: Any])
    }

    func testAppIntrospectResultsPassStrictValidationAndDaemonMessagesDecode() throws {
        let app = FrontmostAppInfo(name: "Freeform", bundleId: "com.apple.freeform", windowTitle: nil)
        let id = "6f1c2b8a-3d4e-4f5a-8b6c-7d8e9f0a1b2c"
        let results = [
            IntrospectResultPayload(requestId: id, kind: .menuBar, status: .ok, app: app, complete: true, elapsedMs: 28.4, items: [
                .object(["id": .string("m1"), "path": .array([.string("Insert"), .string("Oval")]), "enabled": .bool(true),
                         "marked": .bool(false), "shortcut": .string("⌥⌘O")])]),
            IntrospectResultPayload(requestId: id, kind: .axSubtree, status: .partial, app: app, complete: false, elapsedMs: 150, items: [
                .object(["id": .string("x1"), "role": .string("AXSlider"), "bounds": .array([10, 20, 30, 40].map { .number($0) }),
                         "value": .number(0.5), "enabled": .bool(true), "actions": .array([.string("AXIncrement")])])]),
            IntrospectResultPayload(requestId: id, kind: .visualOcr, status: .ok, app: app, complete: true, elapsedMs: 61.25, items: [
                .object(["text": .string("12"), "bounds": .array([485, 310, 515, 340].map { .number($0) }), "confidence": .number(0.96)])]),
            .failure(IntrospectRequestPayload(requestId: id, kind: .visualOcr), app: nil, elapsedMs: 0.4, error: "no frame has been sent yet"),
        ]
        let lines = try results.map { try EnvelopeCodec.encode(type: MessageType.introspectResult, payload: $0) }
        let output = try runDaemon(lines)
        let validated = try XCTUnwrap(output["validated"] as? [[String: Any]])
        XCTAssertEqual(validated.count, results.count)
        for (i, row) in validated.enumerated() {
            XCTAssertEqual(row["ok"] as? Bool, true, "result \(i) rejected: \(row["error"] ?? "")")
        }
        let outgoing = try XCTUnwrap(output["outgoing"] as? [String])
        let outcome = try EnvelopeCodec.payload(TurnOutcomePayload.self, from: outgoing[0])
        XCTAssertEqual(outcome.statusValue, .partial)
        XCTAssertEqual(outcome.remaining, ["Two hands"])
        let menu = try EnvelopeCodec.payload(IntrospectRequestPayload.self, from: outgoing[1])
        XCTAssertEqual(menu.kind, .menuBar)
        XCTAssertEqual(menu.pathPrefix, ["Insert"])
        let ocr = try EnvelopeCodec.payload(IntrospectRequestPayload.self, from: outgoing[2])
        XCTAssertEqual(ocr.normalizedROI?.array, [100, 100, 900, 900])
        let execute = try EnvelopeCodec.payload(ActionExecutePayload.self, from: outgoing[3])
        XCTAssertEqual(execute.actions.map(\.tool), [.menuSelect, .menuSelect, .axAction, .mousePath])
        XCTAssertNil(execute.actions[0].args.reason, "planner-only fields are not on the wire")
        XCTAssertEqual(execute.actions[3].args.points, [[500, 500], [560, 440]])
        XCTAssertEqual(try MousePathPlan.validate(points: execute.actions[3].args.points, modifiers: execute.actions[3].args.modifiers).count, 2)
    }
}
