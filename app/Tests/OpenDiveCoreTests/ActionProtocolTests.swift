// ABOUTME: Decodes action.execute envelopes exactly as the daemon emits them (tools.py ACTIONS models dumped with
// ABOUTME: exclude_none, minus reason/risk_level) for every desktop tool; also key combos, app resolution and log lines.

import Foundation
import XCTest
@testable import OpenDiveCore

final class ActionExecuteDecodingTests: XCTestCase {
    private let batch = "0f8fad5b-d9cb-469f-a165-70867728950e"

    /// Wraps one daemon-shaped action (`{"action_id","tool","args"}`) in a full envelope and decodes it.
    private func decode(_ actions: String, stop: Bool = true, speed: String = "normal",
                        file: StaticString = #filePath, line: UInt = #line) throws -> ActionExecutePayload {
        let text = """
        {"type":"action.execute","id":"7c9e6679-7425-40de-944b-e07fc1f90ae7","ts":1765746744861,
         "payload":{"batch_id":"\(batch)","speed":"\(speed)","stop_on_ui_change":\(stop),"actions":[\(actions)]}}
        """
        XCTAssertEqual(try EnvelopeCodec.header(of: text).type, MessageType.actionExecute, file: file, line: line)
        return try EnvelopeCodec.payload(ActionExecutePayload.self, from: text)
    }

    private func one(_ tool: String, _ args: String) throws -> ActionSpec {
        let p = try decode(#"{"action_id":"a1b2c3d4-0000-4000-8000-000000000001","tool":"\#(tool)","args":\#(args)}"#)
        XCTAssertEqual(p.batchId, batch)
        XCTAssertEqual(p.actions.count, 1)
        return p.actions[0]
    }

    func testFocusApp() throws {
        let a = try one("focus_app", #"{"app_name":"Calendar"}"#)
        XCTAssertEqual(a.tool, .focusApp)
        XCTAssertEqual(a.args.appName, "Calendar")
    }

    func testMouseClickWithPydanticDefaults() throws {
        // Click dumps defaults: button, clicks, modifiers ([]) are not None so they are always present.
        let a = try one("mouse_click", #"{"x":512,"y":300,"button":"left","clicks":1,"modifiers":[]}"#)
        XCTAssertEqual(a.tool, .mouseClick)
        XCTAssertEqual(a.args.x, 512)
        XCTAssertEqual(a.args.y, 300)
        XCTAssertEqual(a.args.button, "left")
        XCTAssertEqual(a.args.clicks, 1)
        XCTAssertEqual(a.args.modifiers, [])
        let e = try one("mouse_click", #"{"element_id":"e6","button":"right","clicks":2,"modifiers":["cmd","shift","opt","ctrl"]}"#)
        XCTAssertEqual(e.args.elementId, "e6")
        XCTAssertNil(e.args.x)
        XCTAssertEqual(e.args.modifiers?.compactMap(KeyMap.modifier(named:)).count, 4, "every daemon modifier literal maps")
    }

    func testMouseMove() throws {
        let a = try one("mouse_move", #"{"element_id":"e12"}"#)
        XCTAssertEqual(a.tool, .mouseMove)
        XCTAssertEqual(a.args.elementId, "e12")
    }

    func testMouseDrag() throws {
        let a = try one("mouse_drag", #"{"from_x":100,"from_y":200,"to_x":800,"to_y":900}"#)
        XCTAssertEqual(a.tool, .mouseDrag)
        XCTAssertEqual([a.args.fromX, a.args.fromY, a.args.toX, a.args.toY], [100, 200, 800, 900])
        XCTAssertNil(a.args.durationMs, "duration_ms is excluded when None")
        let timed = try one("mouse_drag", #"{"from_x":0,"from_y":0,"to_x":1000,"to_y":1000,"duration_ms":600}"#)
        XCTAssertEqual(timed.args.durationMs, 600)
    }

    func testScrollWithAndWithoutTarget() throws {
        let a = try one("scroll", #"{"dx":0,"dy":-5}"#)
        XCTAssertEqual(a.tool, .scroll)
        XCTAssertEqual(a.args.dy, -5)
        XCTAssertNil(a.args.x)
        let targeted = try one("scroll", #"{"x":500,"y":500,"dx":3,"dy":0}"#)
        XCTAssertEqual(targeted.args.dx, 3)
        XCTAssertEqual(targeted.args.x, 500)
    }

    func testTypeText() throws {
        let a = try one("type_text", #"{"text":"Team sync \"Q4\" ✅","submit":false,"clear_first":true}"#)
        XCTAssertEqual(a.tool, .typeText)
        XCTAssertEqual(a.args.text, "Team sync \"Q4\" ✅")
        XCTAssertEqual(a.args.submit, false)
        XCTAssertEqual(a.args.clearFirst, true)
    }

    func testKeyPress() throws {
        let a = try one("key_press", #"{"keys":["cmd","n"],"repeat":1}"#)
        XCTAssertEqual(a.tool, .keyPress)
        XCTAssertEqual(a.args.keys, ["cmd", "n"])
        XCTAssertEqual(a.args.repeat, 1)
        XCTAssertEqual(try KeyMap.chord(a.args.keys!), KeyChord(keyCode: 45, modifiers: .command))
    }

    func testWait() throws {
        let a = try one("wait", #"{"ms":800}"#)
        XCTAssertEqual(a.tool, .wait)
        XCTAssertEqual(InputPolicy.clampedWaitMs(a.args.ms), 800)
    }

    func testBatchActionsArriveFlattened() throws {
        // state.execute() flattens batch_actions into one action.execute with N actions and the batch's stop flag.
        let p = try decode("""
        {"action_id":"a1b2c3d4-0000-4000-8000-000000000001","tool":"focus_app","args":{"app_name":"Calendar"}},
        {"action_id":"a1b2c3d4-0000-4000-8000-000000000002","tool":"key_press","args":{"keys":["cmd","n"],"repeat":1}},
        {"action_id":"a1b2c3d4-0000-4000-8000-000000000003","tool":"type_text","args":{"text":"Dentist","submit":true,"clear_first":false}},
        {"action_id":"a1b2c3d4-0000-4000-8000-000000000004","tool":"wait","args":{"ms":300}}
        """, stop: false, speed: "fastest")
        XCTAssertEqual(p.actions.map(\.tool), [.focusApp, .keyPress, .typeText, .wait])
        XCTAssertEqual(p.stopOnUiChange, false)
        XCTAssertEqual(p.speed, .fastest)
        XCTAssertEqual(InputPolicy.validate(p), .ok)
    }

    func testEveryDaemonDesktopToolNameDecodes() {
        // daemon/src/opendive_daemon/tools.py ACTIONS keys + v1.3 NATIVE keys (native_commands).
        let daemonTools = ["mouse_click", "mouse_move", "mouse_drag", "scroll", "type_text", "key_press", "focus_app", "wait",
                           "menu_select", "ax_action", "mouse_path"]
        XCTAssertEqual(Set(daemonTools), Set(ActionTool.allCases.map(\.rawValue)))
    }

    func testUndecodablePayloadStillYieldsErrorResult() {
        let raw = """
        {"type":"action.execute","id":"x","ts":1,"payload":{"batch_id":"\(batch)","speed":"normal","stop_on_ui_change":true,
         "actions":[{"action_id":"a1","tool":"batch_actions","args":{}}]}}
        """
        XCTAssertThrowsError(try EnvelopeCodec.payload(ActionExecutePayload.self, from: raw))
        let result = ActionLogFormatter.undecodableResult(rawEnvelope: raw, error: NSError(domain: "t", code: 1))
        XCTAssertEqual(result?.batchId, batch)
        XCTAssertEqual(result?.actionId, "a1")
        XCTAssertEqual(result?.status, .error)
        XCTAssertTrue(result?.error?.contains("batch_actions") == true)
    }

    func testResultEncodesDaemonResultSchema() throws {
        let result = ActionResultPayload(actionId: "a1", batchId: batch, status: .ok, completedCount: 1, elapsedMs: 912, error: nil)
        let json = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(result)) as! [String: Any]
        // protocol.py "action.result": action_id, batch_id, status, completed_count, elapsed_ms, error.
        XCTAssertEqual(Set(json.keys), ["action_id", "batch_id", "status", "completed_count", "elapsed_ms", "error"])
        XCTAssertTrue(json["error"] is NSNull)
        XCTAssertEqual(json["status"] as? String, "ok")
    }
}

final class KeyComboTests: XCTestCase {
    func testPlusJoinedCombosFromModels() throws {
        XCTAssertEqual(try KeyMap.chord(["cmd+space"]), KeyChord(keyCode: 49, modifiers: .command))
        XCTAssertEqual(try KeyMap.chord(["Cmd + Shift + T"]), KeyChord(keyCode: 17, modifiers: [.command, .shift]))
        XCTAssertEqual(try KeyMap.chord(["cmd", "shift+t"]), KeyChord(keyCode: 17, modifiers: [.command, .shift]))
        XCTAssertEqual(try KeyMap.chord(["cmd++"]), KeyChord(keyCode: 24, modifiers: .command), "zoom in")
        XCTAssertEqual(try KeyMap.chord(["+"]), KeyChord(keyCode: 24, modifiers: []))
        XCTAssertThrowsError(try KeyMap.chord(["cmd+nosuchkey"]))
    }
}

final class AppNameResolverTests: XCTestCase {
    private let fakeFolders: [String: [String]] = [
        "/Applications": ["Google Chrome.app", "Slack.app", "Safari.app", "Microsoft Word.app"],
        "/System/Applications": ["Calendar.app", "Notes.app", "Reminders.app", "Messages.app", "System Settings.app", "Music.app"],
        "/System/Applications/Utilities": ["Terminal.app", "Activity Monitor.app"],
    ]
    private func resolve(_ name: String) -> String? {
        AppNameResolver.resolve(name, directories: ["/Applications", "/System/Applications", "/System/Applications/Utilities"],
                                listing: { self.fakeFolders[$0] })?.path
    }

    func testBuiltInsLiveInSystemApplications() {
        XCTAssertEqual(resolve("Calendar"), "/System/Applications/Calendar.app")
        XCTAssertEqual(resolve("Notes"), "/System/Applications/Notes.app")
        XCTAssertEqual(resolve("Reminders"), "/System/Applications/Reminders.app")
        XCTAssertEqual(resolve("Terminal"), "/System/Applications/Utilities/Terminal.app")
        XCTAssertEqual(resolve("Slack"), "/Applications/Slack.app")
    }

    func testCaseAndPhrasingVariants() {
        XCTAssertEqual(resolve("calendar"), "/System/Applications/Calendar.app")
        XCTAssertEqual(resolve("CALENDAR.app"), "/System/Applications/Calendar.app")
        XCTAssertEqual(resolve("the Calendar app"), "/System/Applications/Calendar.app")
        XCTAssertEqual(resolve("Apple Notes"), "/System/Applications/Notes.app")
        XCTAssertEqual(resolve(" \"Messages\". "), "/System/Applications/Messages.app")
        XCTAssertEqual(resolve("activity  monitor"), "/System/Applications/Utilities/Activity Monitor.app")
    }

    func testAliases() {
        XCTAssertEqual(resolve("System Preferences"), "/System/Applications/System Settings.app")
        XCTAssertEqual(resolve("iCal"), "/System/Applications/Calendar.app")
        XCTAssertEqual(resolve("iTunes"), "/System/Applications/Music.app")
        XCTAssertEqual(resolve("chrome"), "/Applications/Google Chrome.app")
        XCTAssertEqual(resolve("word"), "/Applications/Microsoft Word.app")
    }

    func testUnknownAndEmpty() {
        XCTAssertNil(resolve("Nonexistent Thing"))
        XCTAssertNil(resolve("   "))
        XCTAssertNil(resolve(".app"))
    }

    func testRunningAppMatchingAndBundleIds() {
        XCTAssertTrue(AppNameResolver.matches(localizedName: "Calendar", bundleIdentifier: "com.apple.iCal", query: "calendar app"))
        XCTAssertTrue(AppNameResolver.matches(localizedName: "Calendar", bundleIdentifier: "com.apple.iCal", query: "com.apple.iCal"))
        XCTAssertFalse(AppNameResolver.matches(localizedName: "CalendarAgent", bundleIdentifier: "com.apple.CalendarAgent", query: "Calendar"))
        XCTAssertTrue(AppNameResolver.looksLikeBundleIdentifier("com.apple.iCal"))
        XCTAssertFalse(AppNameResolver.looksLikeBundleIdentifier("Calendar"))
        XCTAssertFalse(AppNameResolver.looksLikeBundleIdentifier("Foo.Bar.app"))
    }

    /// Real filesystem lookup on this Mac (the live bug: focus_app("Calendar")).
    func testRealCalendarResolvesToSystemApplications() throws {
        guard FileManager.default.fileExists(atPath: "/System/Applications/Calendar.app") else {
            throw XCTSkip("Calendar.app not installed")
        }
        XCTAssertEqual(AppNameResolver.resolve("Calendar")?.path, "/System/Applications/Calendar.app")
        XCTAssertEqual(AppNameResolver.resolve("calendar app")?.path, "/System/Applications/Calendar.app")
        XCTAssertEqual(AppNameResolver.resolve("Notes")?.path, "/System/Applications/Notes.app")
        XCTAssertEqual(AppNameResolver.resolve("System Preferences")?.path, "/System/Applications/System Settings.app")
        XCTAssertEqual(AppNameResolver.resolve("Terminal")?.path, "/System/Applications/Utilities/Terminal.app")
        let safari = try XCTUnwrap(AppNameResolver.resolve("Safari"), "Safari resolves via /Applications or the Cryptex")
        XCTAssertTrue(FileManager.default.fileExists(atPath: safari.path))
        XCTAssertNil(AppNameResolver.resolve("Definitely Not An Installed App 12345"))
    }
}

final class ActionLogFormatterTests: XCTestCase {
    func testSummaryRedactsTypedText() {
        let p = ActionExecutePayload(batchId: "b", speed: .normal, stopOnUiChange: true, actions: [
            ActionSpec(actionId: "1", tool: .focusApp, args: ActionArgs(appName: "Calendar")),
            ActionSpec(actionId: "2", tool: .keyPress, args: ActionArgs(keys: ["cmd", "n"])),
            ActionSpec(actionId: "3", tool: .typeText, args: ActionArgs(text: "secret meeting", submit: true)),
            ActionSpec(actionId: "4", tool: .mouseClick, args: ActionArgs(x: 512, y: 300)),
        ])
        let line = ActionLogFormatter.summary(p)
        XCTAssertEqual(line, "focus_app(app_name=Calendar) · key_press(keys=cmd+n) · type_text(len=14, submit) · mouse_click((512,300))")
        XCTAssertFalse(line.contains("secret"))
    }
}
