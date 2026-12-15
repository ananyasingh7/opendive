// ABOUTME: Headless cross-language wire test for the reactive_reflex capability: Swift-encoded reactive.event/ended and
// ABOUTME: reactive_end frame_meta are validated by the real daemon protocol.parse (strict Pydantic); daemon-encoded
// ABOUTME: reactive.start/cancel are decoded by Swift. No screen, no input; skipped when uv or daemon/ is unavailable.

import Foundation
import XCTest
@testable import OpenDiveCore

final class ReactiveWireDaemonTests: XCTestCase {
    private static let daemonDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("daemon")

    private static func findUV() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["/opt/homebrew/bin/uv", "/usr/local/bin/uv", "\(home)/.local/bin/uv", "\(home)/.cargo/bin/uv"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Python side: validates every stdin line with protocol.parse and emits daemon-encoded reactive.start/cancel the
    /// way state.reactive_click builds them (ReactiveClick → model_dump(exclude_none) + ids → protocol.encode).
    private static let script = #"""
import json, sys
from opendive_daemon import protocol as P
validated = []
for line in sys.stdin.read().splitlines():
    if not line.strip():
        continue
    try:
        kind, payload = P.parse(line)
        validated.append({"ok": True, "type": kind, "payload": payload.model_dump(mode="json")})
    except Exception as e:
        validated.append({"ok": False, "error": str(e).splitlines()[0][:200]})
rid = "6f1c2b8a-3d4e-4f5a-8b6c-7d8e9f0a1b2c"
fid = "0a1b2c3d-4e5f-4a6b-8c7d-8e9f0a1b2c3d"
sigs = {
    "color_blob": {"rgb": [31, 153, 77], "tolerance": 24, "min_area_px": 50},
    "diff_centroid": {"diff_threshold": 28},
    "template_match": {"template_roi": [600, 600, 700, 660], "tolerance": 20},
    "text_match": {"text": "Continue"},
    "ax_appear": {"ax_role": "AXButton", "ax_label": "Allow"},
}
outgoing = []
for mode, sig in sigs.items():
    action = {"tool": "key_press", "keys": ["Return"]} if mode == "ax_appear" else {"tool": "mouse_click", "offset_x": 3}
    args = P.ReactiveClick.model_validate_json(json.dumps({
        "mode": mode, "roi": [0, 0, 1000, 1000], "signature": sig, "action": action,
        "max_actions": 5, "max_cpm": 300, "timeout_ms": 5000, "stop_on": {"count": 5, "signature_absent_ms": 1500}}))
    opts = args.model_dump(exclude_none=True)
    opts.update(reactive_id=rid, basis_frame_id=fid, display_id=1)
    opts["action"] = args.action.model_dump()
    outgoing.append(P.encode("reactive.start", **opts))
for reason in ["barge_in", "user_override", "session_stop", "daemon_cancel"]:
    outgoing.append(P.encode("reactive.cancel", reactive_id=rid, reason=reason))
print(json.dumps({"validated": validated, "outgoing": outgoing, "capabilities": P.CAPABILITIES}))
"""#

    private func runDaemon(_ lines: [String]) throws -> [String: Any] {
        guard ProcessInfo.processInfo.environment["OPENDIVE_SKIP_DAEMON_WIRE"] == nil else { throw XCTSkip("OPENDIVE_SKIP_DAEMON_WIRE set") }
        guard let uv = Self.findUV() else { throw XCTSkip("uv not installed") }
        guard FileManager.default.fileExists(atPath: Self.daemonDir.appendingPathComponent("src/opendive_daemon/protocol.py").path)
        else { throw XCTSkip("daemon/ not checked out next to app/") }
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

    private let rid = "6f1c2b8a-3d4e-4f5a-8b6c-7d8e9f0a1b2c"

    /// Every reactive message the app can emit, encoded by the production Swift encoders.
    private func appMessages() throws -> [(name: String, line: String)] {
        var out: [(String, String)] = []
        out.append(("event", try EnvelopeCodec.encode(type: MessageType.reactiveEvent,
                                                       payload: ReactiveEventPayload(reactiveId: rid, actions: 3, lastReactionMs: 21.43, staleRejected: 1))))
        out.append(("event_no_reaction", try EnvelopeCodec.encode(type: MessageType.reactiveEvent,
                                                                   payload: ReactiveEventPayload(reactiveId: rid, actions: 0, lastReactionMs: nil, staleRejected: 0))))
        let reasons: [ReactiveEndReason] = [.done, .countReached, .absentTimeout, .timeout, .userOverride, .escEsc, .sessionStop, .windowChanged,
                                            .redacted, .blockedGuideMode, .cancelled, .error]
        for reason in reasons {
            // Whole-number doubles (elapsed 1500.0 → `1500`) must still satisfy strict float fields.
            let ended = ReactiveEndedPayload(reactiveId: rid, reason: reason, actions: 5, misses: 0, staleRejected: 2, elapsedMs: 1500,
                                             clicksPerMin: 200, reactionMeanMs: reason == .error ? nil : 22.1,
                                             reactionP50Ms: reason == .error ? nil : 21, reactionP95Ms: reason == .error ? nil : 28.9,
                                             error: reason == .error ? "boom" : nil)
            out.append(("ended_\(reason.rawValue)", try EnvelopeCodec.encode(type: MessageType.reactiveEnded, payload: ended)))
        }
        let meta = FrameMetaPayload(frameId: "1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d", mimeType: "image/jpeg", displayId: 1, width: 1024,
                                    height: 576, trigger: .reactiveEnd,
                                    frontmostApp: FrontmostAppInfo(name: "Calendar", bundleId: "com.apple.iCal", windowTitle: "Calendar"),
                                    axElements: [], redactedRegions: [],
                                    timing: FrameTiming(capturedAtMs: 123456.78, frameAgeMs: 4, composeMs: 5.55, axMs: 0, bytes: 43210))
        out.append(("frame_meta_reactive_end", try EnvelopeCodec.encode(type: MessageType.perceptionFrameMeta, payload: meta)))
        return out
    }

    func testAppReactiveMessagesPassDaemonStrictValidation() throws {
        let messages = try appMessages()
        // Negative control: proves strict validation is live (unknown reason, extra field).
        let bad = messages[2].line.replacingOccurrences(of: "\"reason\":\"done\"", with: "\"reason\":\"bogus\"")
        let extra = messages[0].line.replacingOccurrences(of: "\"actions\":3", with: "\"actions\":3,\"surprise\":1")
        let result = try runDaemon(messages.map(\.line) + [bad, extra])
        let validated = try XCTUnwrap(result["validated"] as? [[String: Any]])
        XCTAssertEqual(validated.count, messages.count + 2)
        for (i, message) in messages.enumerated() {
            XCTAssertEqual(validated[i]["ok"] as? Bool, true, "\(message.name) rejected: \(validated[i]["error"] ?? "")")
        }
        XCTAssertEqual(validated[messages.count]["ok"] as? Bool, false, "bogus reason must be rejected")
        XCTAssertEqual(validated[messages.count + 1]["ok"] as? Bool, false, "extra field must be rejected")
        // Values survive the trip (rounding, null handling).
        let event = try XCTUnwrap(validated[0]["payload"] as? [String: Any])
        XCTAssertEqual(event["last_reaction_ms"] as? Double, 21.4)
        let meta = try XCTUnwrap(validated[messages.count - 1]["payload"] as? [String: Any])
        XCTAssertEqual(meta["trigger"] as? String, "reactive_end")
        XCTAssertNil(meta["roi"] as? [Int], "verification frame must be a full frame (daemon ignores ROI reactive_end)")
        XCTAssertEqual((meta["timing"] as? [String: Any])?["compose_ms"] as? Double, 5.6)
        // Capabilities: the app advertises exactly what the daemon knows.
        XCTAssertEqual(Set(try XCTUnwrap(result["capabilities"] as? [String])), Set(Capability.all))
    }

    func testDaemonReactiveStartAndCancelDecodeInSwift() throws {
        let result = try runDaemon([])
        let outgoing = try XCTUnwrap(result["outgoing"] as? [String])
        XCTAssertEqual(outgoing.count, 9)
        var modes: Set<ReactiveMode> = []
        for line in outgoing.prefix(5) {
            XCTAssertEqual(try EnvelopeCodec.header(of: line).type, MessageType.reactiveStart)
            let start = try EnvelopeCodec.payload(ReactiveStartPayload.self, from: line)
            modes.insert(start.mode)
            XCTAssertEqual(start.reactiveId, rid)
            XCTAssertEqual(start.displayId, 1)
            XCTAssertEqual(start.roi, [0, 0, 1000, 1000])
            XCTAssertEqual(start.maxActions, 5)
            XCTAssertEqual(start.stopOn, ReactiveStopOn(signatureAbsentMs: 1500, count: 5))
            XCTAssertEqual(start.cooldownMs, 30, "daemon default is sent explicitly")
            XCTAssertEqual(start.stableFrames, 1)
            // The engine's own validation accepts what the daemon sends (act mode).
            if case .failure(let rejection) = ReactiveLimits.validate(start, mode: .act) {
                XCTFail("\(start.mode) rejected by app: \(rejection.message ?? "")")
            }
            switch start.mode {
            case .axAppear:
                XCTAssertEqual(start.action.tool, .keyPress)
                XCTAssertEqual(start.action.keys, ["Return"])
                XCTAssertEqual(start.signature?.axLabel, "Allow")
            case .templateMatch:
                XCTAssertEqual(start.signature?.templateRoi, [600, 600, 700, 660])
                XCTAssertEqual(start.action.offsetX, 3)
            case .colorBlob:
                XCTAssertEqual(start.signature?.rgb, [31, 153, 77])
            case .diffCentroid:
                XCTAssertEqual(start.signature?.diffThreshold, 28)
            case .textMatch:
                XCTAssertEqual(start.signature?.text, "Continue")
            }
        }
        XCTAssertEqual(modes, Set(ReactiveMode.allCases))
        let reasons = try outgoing.suffix(4).map { line -> String? in
            XCTAssertEqual(try EnvelopeCodec.header(of: line).type, MessageType.reactiveCancel)
            return try EnvelopeCodec.payload(ReactiveCancelPayload.self, from: line).reason
        }
        XCTAssertEqual(reasons, ["barge_in", "user_override", "session_stop", "daemon_cancel"])
    }
}
