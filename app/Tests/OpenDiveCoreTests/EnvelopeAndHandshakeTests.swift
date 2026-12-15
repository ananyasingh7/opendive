// ABOUTME: Tests JSON envelope shape, contract-example payload decoding, and the daemon launch handshake.
// ABOUTME: Payload examples are copied from docs/IPC_CONTRACT.md §6 to catch key-name drift.

import XCTest
@testable import OpenDiveCore

final class EnvelopeAndHandshakeTests: XCTestCase {
    private func object(_ json: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    func testPingEnvelopeShape() throws {
        let text = try EnvelopeCodec.encode(type: MessageType.ping, payload: EmptyPayload())
        let obj = try object(text)
        XCTAssertEqual(obj["type"] as? String, "ping")
        XCTAssertNotNil(obj["id"] as? String)
        XCTAssertNotNil(obj["ts"] as? Int64 ?? (obj["ts"] as? Int).map(Int64.init))
        XCTAssertEqual((obj["payload"] as? [String: Any])?.count, 0)
        XCTAssertEqual(Set(obj.keys), ["type", "id", "ts", "payload"])
    }

    func testSessionStartKeys() throws {
        let payload = SessionStartPayload(
            mode: .act, speed: .normal,
            display: DisplayDescriptor(id: 1, name: "Studio Display", width: 2560, height: 1440, scale: 2),
            pttEnabled: false)
        let obj = try object(try EnvelopeCodec.encode(type: MessageType.sessionStart, payload: payload))
        let p = try XCTUnwrap(obj["payload"] as? [String: Any])
        XCTAssertEqual(p["mode"] as? String, "act")
        XCTAssertEqual(p["speed"] as? String, "normal")
        XCTAssertEqual(p["ptt_enabled"] as? Bool, false)
        let display = try XCTUnwrap(p["display"] as? [String: Any])
        XCTAssertEqual(display["width"] as? Int, 2560)
        XCTAssertEqual(display["scale"] as? Double, 2.0)
    }

    func testConfigUpdateOmitsNilFields() throws {
        let obj = try object(try EnvelopeCodec.encode(type: MessageType.sessionConfigUpdate,
                                                     payload: SessionConfigUpdatePayload(speed: .fastest, micMuted: true)))
        let p = try XCTUnwrap(obj["payload"] as? [String: Any])
        XCTAssertEqual(Set(p.keys), ["speed", "mic_muted"])
    }

    func testFrameMetaEmitsExplicitNulls() throws {
        let meta = FrameMetaPayload(
            frameId: "f", mimeType: "image/jpeg", displayId: 1, width: 1440, height: 900, trigger: .onDemand,
            frontmostApp: FrontmostAppInfo(name: "Mail", bundleId: "com.apple.mail", windowTitle: nil),
            axElements: [AXElementInfo(id: "e1", role: "AXButton", label: "Send", value: nil, bounds: [820, 410, 895, 448], secure: false)],
            redactedRegions: [RedactedRegionInfo(reason: "sensitive_app:1Password", bounds: [40, 410, 380, 620])])
        let text = try EnvelopeCodec.encode(type: MessageType.perceptionFrameMeta, payload: meta)
        XCTAssertTrue(text.contains("\"value\":null"))
        XCTAssertTrue(text.contains("\"window_title\":null"))
        XCTAssertTrue(text.contains("\"trigger\":\"on_demand\""))
        XCTAssertTrue(text.contains("\"redacted_regions\""))
    }

    func testActionResultKeys() throws {
        let r = ActionResultPayload(actionId: "a", batchId: "b", status: .blockedGuideMode, completedCount: 0, elapsedMs: 1, error: nil)
        let text = try EnvelopeCodec.encode(type: MessageType.actionResult, payload: r)
        XCTAssertTrue(text.contains("\"status\":\"blocked_guide_mode\""))
        XCTAssertTrue(text.contains("\"error\":null"))
        XCTAssertTrue(text.contains("\"completed_count\":0"))
    }

    func testDecodeActionExecuteFromContract() throws {
        let text = """
        {"type":"action.execute","id":"x","ts":1797280000000,"payload":{
          "batch_id":"b1","speed":"fastest","stop_on_ui_change":true,
          "actions":[{"action_id":"a1","tool":"mouse_click","args":{"x":500,"y":420,"element_id":"e1","button":"left","clicks":1,"modifiers":[]}},
                     {"action_id":"a2","tool":"type_text","args":{"text":"hi","submit":true,"clear_first":false}},
                     {"action_id":"a3","tool":"key_press","args":{"keys":["cmd","k"],"repeat":2}}]}}
        """
        XCTAssertEqual(try EnvelopeCodec.header(of: text).type, MessageType.actionExecute)
        let p = try EnvelopeCodec.payload(ActionExecutePayload.self, from: text)
        XCTAssertEqual(p.batchId, "b1")
        XCTAssertEqual(p.speed, .fastest)
        XCTAssertEqual(p.actions.map(\.tool), [.mouseClick, .typeText, .keyPress])
        XCTAssertEqual(p.actions[0].args.elementId, "e1")
        XCTAssertEqual(p.actions[0].args.x, 500)
        XCTAssertEqual(p.actions[1].args.submit, true)
        XCTAssertEqual(p.actions[2].args.repeat, 2)
    }

    func testDecodeDaemonMessagesFromContract() throws {
        let state = try EnvelopeCodec.payload(StateChangedPayload.self, from:
            #"{"type":"state.changed","id":"1","ts":1,"payload":{"state":"LISTENING","previous":"IDLE","reason":"session_started"}}"#)
        XCTAssertEqual(state.state, .listening)
        XCTAssertEqual(state.previous, .idle)

        let safety = try EnvelopeCodec.payload(SafetyPromptPayload.self, from:
            #"{"type":"safety.prompt","id":"1","ts":1,"payload":{"request_id":"r","risk_level":"high","title":"Send","description":"d","action_summary":"s","anchor_bounds":[820,410,895,448],"countdown_ms":null}}"#)
        XCTAssertEqual(safety.riskLevel, .high)
        XCTAssertNil(safety.countdownMs)
        XCTAssertEqual(safety.anchorBounds, [820, 410, 895, 448])

        let transcript = try EnvelopeCodec.payload(TranscriptPayload.self, from:
            #"{"type":"transcript.append","id":"1","ts":1,"payload":{"entry_id":"e","role":"assistant","text":"Hi","tool_summary":"mouse_click(element_id=\"e6\")","telemetry":{"prompt_tokens":1420,"completion_tokens":184,"cached_tokens":1150,"session_cost_usd":0.0004,"ttft_ms":340}}}"#)
        XCTAssertEqual(transcript.telemetry?.promptTokens, 1420)
        XCTAssertEqual(transcript.toolSummary, "mouse_click(element_id=\"e6\")")

        let models = try EnvelopeCodec.payload(ModelsStatusPayload.self, from:
            #"{"type":"models.status","id":"1","ts":1,"payload":{"stt_ready":true,"tts_ready":true,"vad_ready":true,"downloading":false,"progress":1.0,"detail":"Ready"}}"#)
        XCTAssertTrue(models.allReady)

        let overlay = try EnvelopeCodec.payload(OverlayCommandPayload.self, from:
            #"{"type":"overlay.command","id":"1","ts":1,"payload":{"op":"add","ids":[],"annotation":{"id":"ann-1","kind":"highlight","ttl_ms":8000,"data":{"shape":"box","bounds":[1,2,3,4],"color":"amber","label":"Step 1","pulse":true}}}}"#)
        let annotation = try Annotation.decode(try XCTUnwrap(overlay.annotation), now: 10)
        XCTAssertEqual(annotation.expiresAt, 18)
        guard case .highlight(let h) = annotation.content else { return XCTFail("expected highlight") }
        XCTAssertEqual(h.label, "Step 1")
    }

    // MARK: Handshake

    func testTokenIs64Hex() throws {
        let token = try Handshake.generateToken()
        XCTAssertEqual(token.count, 64)
        XCTAssertTrue(token.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        XCTAssertNotEqual(token, try Handshake.generateToken())
    }

    func testStdinLine() throws {
        let line = Handshake.stdinLine(token: "abc", openRouterAPIKey: nil)
        XCTAssertTrue(line.hasSuffix("\n"))
        XCTAssertEqual(line.filter { $0 == "\n" }.count, 1)
        let obj = try object(String(line.dropLast()))
        XCTAssertEqual(obj["token"] as? String, "abc")
        XCTAssertEqual(obj["openrouter_api_key"] as? String, "")
    }

    func testParseReadyLine() throws {
        let info = try Handshake.parseReadyLine(#"OPENDIVE_READY {"host":"127.0.0.1","port":54321,"protocol_version":1}"# + "\n")
        XCTAssertEqual(info, ReadyInfo(host: "127.0.0.1", port: 54321, protocolVersion: 1))
        XCTAssertNil(try Handshake.parseReadyLine("INFO: Uvicorn running"))
        XCTAssertThrowsError(try Handshake.parseReadyLine("OPENDIVE_READY {bad"))
        XCTAssertThrowsError(try Handshake.parseReadyLine(#"OPENDIVE_READY {"host":"0.0.0.0","port":1,"protocol_version":1}"#))
        XCTAssertThrowsError(try Handshake.parseReadyLine(#"OPENDIVE_READY {"host":"127.0.0.1","port":1,"protocol_version":2}"#))
    }

    func testDaemonArgumentsAndRequest() {
        XCTAssertEqual(Handshake.daemonArguments(daemonDirectory: "/r/daemon"),
                       ["run", "--project", "/r/daemon", "opendive-daemon", "--port", "0", "--token-stdin"])
        let request = Handshake.webSocketRequest(for: ReadyInfo(host: "127.0.0.1", port: 5000, protocolVersion: 1), token: "tok")
        XCTAssertEqual(request.url?.absoluteString, "ws://127.0.0.1:5000/ws")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        XCTAssertNil(request.value(forHTTPHeaderField: "Origin"))
    }
}
