// ABOUTME: Phase 2 hill-climb tests: IPC v1.1 wire types, ROI geometry, vImage composer, post-action settle/push
// ABOUTME: ordering, reactive limits/stale/stability/stop logic, pixel detectors, Chromium AX policy and pacing.

import CoreGraphics
import ImageIO
import XCTest
@testable import OpenDiveCore

// MARK: - IPC v1.1

final class IPCv11Tests: XCTestCase {
    private func json(_ value: some Encodable) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any] ?? [:]
    }

    func testSessionStartAdvertisesAllCapabilities() throws {
        let start = SessionStartPayload(mode: .act, speed: .normal, display: DisplayDescriptor(id: 1, name: "D", width: 10, height: 10, scale: 1),
                                        pttEnabled: false, capabilities: Capability.all)
        let object = try json(start)
        // v1.4 adds hermes_bridge / mcp_broker (sent only to a daemon that negotiated them: SessionStartPayload.make).
        XCTAssertEqual(object["capabilities"] as? [String], ["post_action_push", "roi_capture", "frame_timing", "reactive_reflex",
                                                             "turn_outcomes", "app_introspection", "native_commands",
                                                             "hermes_bridge", "mcp_broker"])
        // v1 peers: omitted when nil.
        let v1 = try json(SessionStartPayload(mode: .act, speed: .normal, display: DisplayDescriptor(id: 1, name: "D", width: 10, height: 10, scale: 1),
                                              pttEnabled: false))
        XCTAssertNil(v1["capabilities"])
    }

    func testReadyLineWithCapabilitiesDecodes() throws {
        let line = #"{"host":"127.0.0.1","port":54321,"protocol_version":1,"capabilities":["post_action_push","roi_capture","frame_timing","reactive_reflex"]}"#
        let ready = try JSONDecoder().decode(ReadyInfo.self, from: Data(line.utf8))
        XCTAssertEqual(ready.capabilities?.count, 4)
        let old = try JSONDecoder().decode(ReadyInfo.self, from: Data(#"{"host":"127.0.0.1","port":1,"protocol_version":1}"#.utf8))
        XCTAssertNil(old.capabilities)
    }

    func testRequestFrameV11Fields() throws {
        let text = #"{"reason":"roi","request_id":"r-1","max_edge":1024,"quality":65,"include_ax":false,"roi":[100,200,600,700],"basis_frame_id":"f-9"}"#
        let p = try JSONDecoder().decode(RequestFramePayload.self, from: Data(text.utf8))
        XCTAssertEqual(p.requestId, "r-1")
        XCTAssertEqual(p.includeAx, false)
        XCTAssertEqual(p.roi, [100, 200, 600, 700])
        XCTAssertEqual(p.basisFrameId, "f-9")
        let v1 = try JSONDecoder().decode(RequestFramePayload.self, from: Data(#"{"reason":"turn_start","max_edge":768,"quality":75}"#.utf8))
        XCTAssertNil(v1.includeAx)
        XCTAssertNil(v1.roi)
    }

    func testActionExecuteCaptureAfter() throws {
        let text = """
        {"batch_id":"b1","speed":"fastest","stop_on_ui_change":true,
         "capture_after":{"observation_id":"o1","max_edge":896,"quality":65,"include_ax":true,"settle_ms_max":120},
         "actions":[{"action_id":"a1","tool":"mouse_click","args":{"x":500,"y":420}}]}
        """
        let p = try JSONDecoder().decode(ActionExecutePayload.self, from: Data(text.utf8))
        XCTAssertEqual(p.captureAfter?.observationId, "o1")
        XCTAssertEqual(p.captureAfter?.maxEdge, 896)
        XCTAssertEqual(p.captureAfter?.settleCap ?? 0, 0.12, accuracy: 1e-9)
        XCTAssertEqual(CaptureAfterSpec(observationId: nil, maxEdge: nil, quality: nil, includeAx: nil, settleMsMax: 99_999).settleCap, 1.0)
        XCTAssertEqual(CaptureAfterSpec(observationId: nil, maxEdge: nil, quality: nil, includeAx: nil, settleMsMax: nil).settleCap, 0.12, accuracy: 1e-9)
    }

    func testFrameMetaV11FieldsAndOmission() throws {
        let timing = FrameTiming(capturedAtMs: 123456.789, frameAgeMs: 4.24, composeMs: 3.11, axMs: 6.44, bytes: 74210)
        let meta = FrameMetaPayload(frameId: "f", mimeType: "image/jpeg", displayId: 1, width: 1024, height: 576, trigger: .postAction,
                                    frontmostApp: nil, axElements: [], redactedRegions: [], batchId: "b", observationId: "o",
                                    roi: [0, 0, 500, 500], basisFrameId: "basis", settleMs: 21.4, settled: true, timing: timing)
        let object = try json(meta)
        XCTAssertEqual(object["trigger"] as? String, "post_action")
        XCTAssertEqual(object["batch_id"] as? String, "b")
        XCTAssertEqual(object["observation_id"] as? String, "o")
        XCTAssertEqual(object["roi"] as? [Int], [0, 0, 500, 500])
        XCTAssertEqual(object["basis_frame_id"] as? String, "basis")
        XCTAssertEqual(object["settle_ms"] as? Double, 21.4)
        XCTAssertEqual(object["settled"] as? Bool, true)
        let t = object["timing"] as? [String: Any]
        XCTAssertEqual(t?["captured_at_ms"] as? Double, 123456.8)
        XCTAssertEqual(t?["frame_age_ms"] as? Double, 4.2)
        XCTAssertEqual(t?["bytes"] as? Int, 74210)
        let plain = try json(FrameMetaPayload(frameId: "f", mimeType: "image/jpeg", displayId: 1, width: 1, height: 1, trigger: .diff,
                                              frontmostApp: nil, axElements: [], redactedRegions: []))
        for key in ["batch_id", "observation_id", "roi", "basis_frame_id", "settle_ms", "settled", "timing"] {
            XCTAssertNil(plain[key], "\(key) must be omitted for v1 peers")
        }
        XCTAssertEqual(FrameTrigger.roi.rawValue, "roi")
        XCTAssertEqual(FrameTrigger.reactiveEnd.rawValue, "reactive_end")
    }

    func testReactiveStartContractExampleDecodes() throws {
        let text = """
        {"reactive_id":"r1","basis_frame_id":"f1","display_id":1,"roi":[0,0,1000,1000],"mode":"color_blob",
         "signature":{"rgb":[0,122,255],"tolerance":45,"min_area_px":100,"max_area_px":50000,"template_roi":[450,450,550,550],
                      "text":"Continue","ax_role":"AXButton","ax_label":"Allow","diff_threshold":28},
         "action":{"tool":"mouse_click","button":"left","keys":null,"offset_x":0,"offset_y":0},
         "cooldown_ms":30,"stable_frames":1,"max_actions":50,"max_cpm":600,"timeout_ms":15000,
         "stop_on":{"signature_absent_ms":2500,"count":50}}
        """
        let p = try JSONDecoder().decode(ReactiveStartPayload.self, from: Data(text.utf8))
        XCTAssertEqual(p.mode, .colorBlob)
        XCTAssertEqual(p.signature?.rgb, [0, 122, 255])
        XCTAssertEqual(p.signature?.templateRoi, [450, 450, 550, 550])
        XCTAssertEqual(p.action.tool, .mouseClick)
        XCTAssertEqual(p.stopOn?.signatureAbsentMs, 2500)
        for mode in ["color_blob", "diff_centroid", "template_match", "text_match", "ax_appear"] {
            XCTAssertNotNil(ReactiveMode(rawValue: mode))
        }
        let cancel = try JSONDecoder().decode(ReactiveCancelPayload.self, from: Data(#"{"reactive_id":"r1","reason":"barge_in"}"#.utf8))
        XCTAssertEqual(cancel.reactiveId, "r1")
    }

    func testReactiveEventAndEndedWire() throws {
        let event = try json(ReactiveEventPayload(reactiveId: "r", actions: 12, lastReactionMs: 21.44, staleRejected: 2))
        XCTAssertEqual(event["last_reaction_ms"] as? Double, 21.4)
        XCTAssertEqual(event["stale_rejected"] as? Int, 2)
        let ended = ReactiveEndedPayload(reactiveId: "r", reason: .countReached, actions: 30, misses: 0, staleRejected: 4, elapsedMs: 4820.51,
                                         clicksPerMin: 373.44, reactionMeanMs: 22.1, reactionP50Ms: 21.3, reactionP95Ms: 28.9, error: nil)
        let data = try JSONEncoder().encode(ended)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("\"error\":null"), "error must always be on the wire")
        let object = try json(ended)
        XCTAssertEqual(object["reason"] as? String, "count_reached")
        XCTAssertEqual(object["clicks_per_min"] as? Double, 373.4)
        XCTAssertEqual(MessageType.reactiveStart, "reactive.start")
        XCTAssertEqual(MessageType.reactiveCancel, "reactive.cancel")
        XCTAssertEqual(MessageType.reactiveEvent, "reactive.event")
        XCTAssertEqual(MessageType.reactiveEnded, "reactive.ended")
        XCTAssertFalse(ReactiveEndReason.userOverride.wantsVerificationFrame)
        XCTAssertFalse(ReactiveEndReason.escEsc.wantsVerificationFrame)
        XCTAssertFalse(ReactiveEndReason.sessionStop.wantsVerificationFrame)
        XCTAssertEqual(ReactiveEndReason.sessionStop.rawValue, "session_stop")
        XCTAssertTrue(ReactiveEndReason.countReached.wantsVerificationFrame)
    }
}

// MARK: - ROI

final class NormalizedROITests: XCTestCase {
    func testClampOrderAndRejectDegenerate() {
        XCTAssertEqual(NormalizedROI([600, 700, 100, 200])?.array, [100, 200, 600, 700])
        XCTAssertEqual(NormalizedROI([-50, 0, 2000, 1000])?.array, [0, 0, 1000, 1000])
        XCTAssertTrue(NormalizedROI([0, 0, 1000, 1000])?.isFull == true)
        XCTAssertNil(NormalizedROI([10, 10, 10, 500]))
        XCTAssertNil(NormalizedROI([1, 2, 3]))
        XCTAssertNil(NormalizedROI(nil))
    }

    func testGlobalRectAndContractMappingBack() {
        let viewport = CGRect(x: 2459, y: -189, width: 2560, height: 1440)
        let roi = NormalizedROI([250, 500, 750, 1000])!
        XCTAssertEqual(roi.globalRect(in: viewport), CGRect(x: 2459 + 640, y: -189 + 720, width: 1280, height: 720))
        // x = round(x1 + nx * (x2 - x1) / 1000)
        let mapped = roi.toViewport(nx: 500, ny: 0)
        XCTAssertEqual(mapped.x, 500)
        XCTAssertEqual(mapped.y, 500)
        XCTAssertEqual(roi.toViewport(nx: 1000, ny: 1000).x, 750)
    }
}

// MARK: - vImage composer

final class VImageComposerTests: XCTestCase {
    /// 400×200 BGRA, left half red, right half blue, with padded rows.
    private func makeBuffer() -> (bytes: [UInt8], width: Int, height: Int, bpr: Int) {
        let w = 400, h = 200, bpr = w * 4 + 64
        var b = [UInt8](repeating: 0, count: bpr * h)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * bpr + x * 4
                if x < w / 2 { b[i] = 0; b[i + 1] = 0; b[i + 2] = 255 } else { b[i] = 255; b[i + 1] = 0; b[i + 2] = 0 }
                b[i + 3] = 255
            }
        }
        return (b, w, h, bpr)
    }

    private func pixel(_ bitmap: ScaledBitmap, _ x: Int, _ y: Int) -> (b: UInt8, g: UInt8, r: UInt8) {
        let p = bitmap.data.assumingMemoryBound(to: UInt8.self) + y * bitmap.rowBytes + x * 4
        return (p[0], p[1], p[2])
    }

    func testTargetSizeNeverUpscales() {
        XCTAssertEqual(VImageComposer.targetSize(source: CGSize(width: 2560, height: 1440), maxEdge: 1024), CGSize(width: 1024, height: 576))
        XCTAssertEqual(VImageComposer.targetSize(source: CGSize(width: 300, height: 200), maxEdge: 1024), CGSize(width: 300, height: 200))
    }

    func testCropScaleKeepsGeometry() throws {
        let buffer = makeBuffer()
        let bitmap = try XCTUnwrap(buffer.bytes.withUnsafeBytes {
            VImageComposer.scale(BGRAView(base: $0.baseAddress!, width: buffer.width, height: buffer.height, bytesPerRow: buffer.bpr),
                                 crop: CGRect(x: 100, y: 0, width: 200, height: 200), to: CGSize(width: 100, height: 100))
        })
        XCTAssertEqual(bitmap.width, 100)
        XCTAssertEqual(bitmap.height, 100)
        XCTAssertGreaterThan(pixel(bitmap, 10, 50).r, 200, "left of the crop is red")
        XCTAssertGreaterThan(pixel(bitmap, 90, 50).b, 200, "right of the crop is blue")
    }

    func testROICropAtNativeSizeIsExactCopy() throws {
        let buffer = makeBuffer()
        let bitmap = try XCTUnwrap(buffer.bytes.withUnsafeBytes {
            VImageComposer.scale(BGRAView(base: $0.baseAddress!, width: buffer.width, height: buffer.height, bytesPerRow: buffer.bpr),
                                 crop: CGRect(x: 190, y: 50, width: 20, height: 10), to: CGSize(width: 20, height: 10))
        })
        XCTAssertEqual(pixel(bitmap, 9, 5).r, 255)
        XCTAssertEqual(pixel(bitmap, 10, 5).b, 255)
    }

    func testRedactionFillAndJPEG() throws {
        let buffer = makeBuffer()
        let bitmap = try XCTUnwrap(buffer.bytes.withUnsafeBytes {
            VImageComposer.scale(BGRAView(base: $0.baseAddress!, width: buffer.width, height: buffer.height, bytesPerRow: buffer.bpr),
                                 crop: CGRect(x: 0, y: 0, width: 400, height: 200), to: CGSize(width: 200, height: 100))
        })
        bitmap.fill([CGRect(x: 10, y: 10, width: 50, height: 20), CGRect(x: 190, y: 90, width: 500, height: 500)], bgra: (b: 0x11, g: 0x0E, r: 0x0D))
        XCTAssertEqual(pixel(bitmap, 20, 15).r, 0x0D)
        XCTAssertEqual(pixel(bitmap, 20, 15).b, 0x11)
        XCTAssertEqual(pixel(bitmap, 195, 95).r, 0x0D, "clipped fill still paints inside the bitmap")
        XCTAssertGreaterThan(pixel(bitmap, 100, 50).b, 200, "outside the fill untouched")
        let jpeg = try XCTUnwrap(bitmap.jpeg(quality: 65))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        XCTAssertEqual(props?[kCGImagePropertyPixelWidth] as? Int, 200)
        XCTAssertEqual(props?[kCGImagePropertyPixelHeight] as? Int, 100)
    }

    func testCropOutsideBufferIsNil() {
        let buffer = makeBuffer()
        let bitmap = buffer.bytes.withUnsafeBytes {
            VImageComposer.scale(BGRAView(base: $0.baseAddress!, width: buffer.width, height: buffer.height, bytesPerRow: buffer.bpr),
                                 crop: CGRect(x: 500, y: 500, width: 10, height: 10), to: CGSize(width: 10, height: 10))
        }
        XCTAssertNil(bitmap)
    }
}

// MARK: - Post-action settle + push ordering

final class SettleTrackerTests: XCTestCase {
    private let ms: UInt64 = 1_000_000

    func testNoReactionPushesAfterQuietWindow() {
        let t = SettleTracker(lastInputNs: 1_000 * ms, cap: 0.12)
        XCTAssertEqual(t.decision(nowNs: 1_010 * ms), .wait(untilNs: 1_000 * ms + t.quietWindowNs))
        XCTAssertEqual(t.decision(nowNs: 1_034 * ms), .push(settled: true, changed: false))
    }

    func testFramesBeforeInputAreNotEvidence() {
        var t = SettleTracker(lastInputNs: 1_000 * ms, cap: 0.12)
        t.observe(frameDisplayNs: 990 * ms)
        XCTAssertEqual(t.changedFrames, 0)
    }

    func testAnimationExtendsUntilQuietThenPushes() {
        var t = SettleTracker(lastInputNs: 1_000 * ms, cap: 0.12)
        for frame in stride(from: 1_016, through: 1_066, by: 16) { t.observe(frameDisplayNs: UInt64(frame) * ms) }
        XCTAssertEqual(t.changedFrames, 4)
        XCTAssertEqual(t.decision(nowNs: 1_080 * ms), .wait(untilNs: 1_064 * ms + t.quietWindowNs))
        XCTAssertEqual(t.decision(nowNs: 1_100 * ms), .push(settled: true, changed: true))
    }

    func testCapPushesUnsettledWhileStillChanging() {
        var t = SettleTracker(lastInputNs: 1_000 * ms, cap: 0.12)
        for frame in stride(from: 1_010, through: 1_118, by: 8) { t.observe(frameDisplayNs: UInt64(frame) * ms) }
        XCTAssertEqual(t.decision(nowNs: 1_120 * ms), .push(settled: false, changed: true))
        XCTAssertEqual(t.settleMs(atNs: 1_120 * ms), 120, accuracy: 1e-9)
    }

    func testPushPlanOrdering() {
        let after = CaptureAfterSpec(observationId: "o1", maxEdge: 896, quality: 65, includeAx: false, settleMsMax: 120)
        XCTAssertEqual(PostActionPush.plan(status: .ok, captureAfter: after),
                       [.sendResult, .settle(cap: 0.12), .pushFrame(observationId: "o1", includeAx: false)])
        for status in [ActionStatus.aborted, .blockedGuideMode, .error] {
            XCTAssertEqual(PostActionPush.plan(status: status, captureAfter: after), [.sendResult], "\(status) must not push a frame")
        }
        XCTAssertEqual(PostActionPush.plan(status: .ok, captureAfter: nil), [.sendResult], "v1 daemons keep request_frame")
    }
}

// MARK: - Reactive policy

final class ReactivePolicyTests: XCTestCase {
    private func start(_ mode: ReactiveMode = .colorBlob, signature: ReactiveSignature? = ReactiveSignature(rgb: [255, 0, 0]),
                       action: ReactiveActionSpec = ReactiveActionSpec(tool: .mouseClick), maxActions: Int? = nil,
                       timeoutMs: Int? = nil, roi: [Int]? = nil) -> ReactiveStartPayload {
        ReactiveStartPayload(reactiveId: "r", roi: roi, mode: mode, signature: signature, action: action, maxActions: maxActions, timeoutMs: timeoutMs)
    }

    func testGuideModeIsBlocked() {
        XCTAssertEqual(ReactiveLimits.validate(start(), mode: .guide), .failure(.blockedGuideMode))
        XCTAssertEqual(ReactiveRejection.blockedGuideMode.reason, .blockedGuideMode)
    }

    func testHardCaps() throws {
        let limits = try ReactiveLimits.validate(start(maxActions: 10_000, timeoutMs: 999_999), mode: .act).get()
        XCTAssertEqual(limits.maxActions, 300)
        XCTAssertEqual(limits.timeoutNs, 60_000 * 1_000_000)
        let low = try ReactiveLimits.validate(start(maxActions: 0, timeoutMs: 1), mode: .act).get()
        XCTAssertEqual(low.maxActions, 1)
        XCTAssertEqual(low.timeoutNs, 100 * 1_000_000)
    }

    func testRateLimitFromCooldownAndCPM() throws {
        var s = start()
        s.cooldownMs = 30
        s.maxCpm = 600 // 100 ms
        XCTAssertEqual(try ReactiveLimits.validate(s, mode: .act).get().minIntervalNs, 100_000_000)
        s.maxCpm = 6000 // 10 ms < cooldown
        XCTAssertEqual(try ReactiveLimits.validate(s, mode: .act).get().minIntervalNs, 30_000_000)
    }

    func testSignatureAndActionValidation() {
        XCTAssertNotNil(failure(ReactiveLimits.validate(start(signature: nil), mode: .act)))
        XCTAssertNotNil(failure(ReactiveLimits.validate(start(.templateMatch, signature: ReactiveSignature()), mode: .act)))
        XCTAssertNotNil(failure(ReactiveLimits.validate(start(.textMatch, signature: ReactiveSignature(text: "  ")), mode: .act)))
        XCTAssertNotNil(failure(ReactiveLimits.validate(start(.axAppear, signature: ReactiveSignature()), mode: .act)))
        XCTAssertNotNil(failure(ReactiveLimits.validate(start(action: ReactiveActionSpec(tool: .typeText)), mode: .act)))
        XCTAssertNotNil(failure(ReactiveLimits.validate(start(action: ReactiveActionSpec(tool: .keyPress)), mode: .act)))
        XCTAssertNotNil(failure(ReactiveLimits.validate(start(roi: [5, 5, 5, 900]), mode: .act)))
        XCTAssertNil(failure(ReactiveLimits.validate(start(.diffCentroid, signature: nil), mode: .act)))
        XCTAssertNil(failure(ReactiveLimits.validate(start(action: ReactiveActionSpec(tool: .keyPress, keys: ["space"])), mode: .act)))
    }

    private func failure(_ r: Result<ReactiveLimits, ReactiveRejection>) -> ReactiveRejection? {
        if case .failure(let e) = r { return e }
        return nil
    }

    func testStaleFilterSameSpotWindowAndKeyActions() {
        let ms: UInt64 = 1_000_000
        var f = StaleFrameFilter(frameInterval: 1.0 / 60, windowIntervals: 6)
        XCTAssertFalse(f.isStale(evidenceNs: 5 * ms, detection: .zero), "nothing to be stale against yet")
        f.noteAction(atNs: 1_000 * ms, point: CGPoint(x: 100, y: 100))
        XCTAssertTrue(f.isStale(evidenceNs: 1_010 * ms, detection: CGPoint(x: 102, y: 101)), "old target at the clicked spot")
        XCTAssertFalse(f.isStale(evidenceNs: 1_010 * ms, detection: CGPoint(x: 400, y: 300)), "new target elsewhere is real")
        XCTAssertFalse(f.isStale(evidenceNs: 1_200 * ms, detection: CGPoint(x: 100, y: 100)), "persistent target after the window")
        XCTAssertFalse(f.reflectsLastAction(frameDisplayNs: 1_010 * ms))
        XCTAssertTrue(f.reflectsLastAction(frameDisplayNs: 1_020 * ms))
        XCTAssertEqual(f.recheckAtNs, 1_000 * ms + f.windowNs + 1)
        f.noteAction(atNs: 2_000 * ms, point: nil)
        XCTAssertTrue(f.isStale(evidenceNs: 2_050 * ms, detection: CGPoint(x: 900, y: 900)), "key actions: whole window")
    }

    /// Live arena (Final verification): at 120 fps a 6-frame window is 50 ms, so a target still fading out 60 ms after
    /// the click was clicked again. The window covers the app's reaction time, which is wall-clock, not frame count.
    func testStaleWindowHasWallClockFloorAtHighFrameRates() {
        let ms: UInt64 = 1_000_000
        XCTAssertEqual(StaleFrameFilter(frameInterval: 1.0 / 120).windowNs, StaleFrameFilter.minimumWindowNs)
        XCTAssertEqual(StaleFrameFilter(frameInterval: 1.0 / 60).windowNs, StaleFrameFilter.minimumWindowNs, "60 fps: 6 frames ≈ the floor (unchanged)")
        XCTAssertEqual(StaleFrameFilter(frameInterval: 1.0 / 30).windowNs, 6 * UInt64(1e9 / 30), "slow streams keep 6 frames")
        var f = StaleFrameFilter(frameInterval: 1.0 / 120)
        f.noteAction(atNs: 1_000 * ms, point: CGPoint(x: 100, y: 100))
        XCTAssertTrue(f.isStale(evidenceNs: 1_080 * ms, detection: CGPoint(x: 101, y: 100)), "target lingering 80 ms is not re-clicked")
        XCTAssertFalse(f.isStale(evidenceNs: 1_080 * ms, detection: CGPoint(x: 300, y: 100)), "a new target elsewhere still fires")
        XCTAssertFalse(f.isStale(evidenceNs: 1_101 * ms, detection: CGPoint(x: 100, y: 100)), "persistent target re-armed after the floor")
        XCTAssertFalse(f.reflectsLastAction(frameDisplayNs: 1_008 * ms), "freshness still one frame interval")
        XCTAssertTrue(f.reflectsLastAction(frameDisplayNs: 1_009 * ms))
    }

    func testStabilityGate() {
        var g = StabilityGate(required: 2, radius: 8)
        XCTAssertFalse(g.observe(CGPoint(x: 10, y: 10)))
        XCTAssertTrue(g.observe(CGPoint(x: 14, y: 12)))
        XCTAssertFalse(g.observe(CGPoint(x: 200, y: 200)), "jump restarts the streak")
        XCTAssertFalse(g.observe(nil))
        var single = StabilityGate(required: 1)
        XCTAssertTrue(single.observe(CGPoint(x: 1, y: 1)))
    }

    func testRunStopReasonsEventsAndStats() throws {
        let ms: UInt64 = 1_000_000
        var s = start(maxActions: 3, timeoutMs: 1000)
        s.stopOn = ReactiveStopOn(signatureAbsentMs: 300, count: 2)
        s.cooldownMs = 0
        s.maxCpm = 6000
        let limits = try ReactiveLimits.validate(s, mode: .act).get()
        var run = ReactiveRun(reactiveId: "r", limits: limits, startedNs: 0)
        XCTAssertNil(run.stopReason(nowNs: 100 * ms))
        XCTAssertEqual(run.stopReason(nowNs: 301 * ms), .absentTimeout)
        run.noteSeen(nowNs: 290 * ms)
        XCTAssertNil(run.stopReason(nowNs: 301 * ms))
        XCTAssertTrue(run.canAct(nowNs: 300 * ms))
        run.noteAction(atNs: 300 * ms, reactionMs: 20)
        XCTAssertFalse(run.canAct(nowNs: 305 * ms), "10 ms min interval")
        XCTAssertNotNil(run.eventIfDue(nowNs: 301 * ms))
        run.noteAction(atNs: 320 * ms, reactionMs: 30)
        XCTAssertNil(run.eventIfDue(nowNs: 400 * ms), "≤4 Hz")
        XCTAssertEqual(run.eventIfDue(nowNs: 560 * ms)?.actions, 2)
        XCTAssertEqual(run.stopReason(nowNs: 330 * ms), .countReached)
        let ended = run.ended(reason: .countReached, nowNs: 600 * ms)
        XCTAssertEqual(ended.actions, 2)
        XCTAssertEqual(ended.reactionP50Ms, 20)
        XCTAssertEqual(ended.reactionMeanMs, 25)
        XCTAssertEqual(ended.clicksPerMin, 200, accuracy: 0.1)

        var timeoutRun = ReactiveRun(reactiveId: "t", limits: limits, startedNs: 0)
        timeoutRun.noteSeen(nowNs: 999 * ms)
        XCTAssertEqual(timeoutRun.stopReason(nowNs: 1000 * ms), .timeout)
    }
}

// MARK: - Detectors

final class ReactiveDetectorTests: XCTestCase {
    /// 300×200 grey BGRA with optional coloured squares.
    private func canvas(_ squares: [(CGRect, (UInt8, UInt8, UInt8))]) -> (bytes: [UInt8], w: Int, h: Int, bpr: Int) {
        let w = 300, h = 200, bpr = w * 4
        var b = [UInt8](repeating: 0, count: bpr * h)
        for y in 0..<h {
            for x in 0..<w {
                var c: (UInt8, UInt8, UInt8) = (100, 100, 100)
                for (rect, color) in squares where rect.contains(CGPoint(x: x, y: y)) { c = color }
                let i = y * bpr + x * 4
                b[i] = c.2; b[i + 1] = c.1; b[i + 2] = c.0; b[i + 3] = 255
            }
        }
        return (b, w, h, bpr)
    }

    func testColorBlobAreaBounds() {
        let c = canvas([(CGRect(x: 50, y: 50, width: 20, height: 20), (230, 30, 40))])
        c.bytes.withUnsafeBytes {
            let view = BGRAView(base: $0.baseAddress!, width: c.w, height: c.h, bytesPerRow: c.bpr)
            let hit = ColorBlobDetector.detect(view, roi: view.bounds, rgb: [230, 30, 40], tolerance: 20, minArea: 100, maxArea: 1000)
            XCTAssertEqual(hit?.point.x ?? 0, 60, accuracy: 2)
            XCTAssertEqual(hit?.areaPx ?? 0, 400, accuracy: 60)
            XCTAssertNil(ColorBlobDetector.detect(view, roi: view.bounds, rgb: [230, 30, 40], tolerance: 20, minArea: 1000, maxArea: 5000))
            XCTAssertNil(ColorBlobDetector.detect(view, roi: view.bounds, rgb: [230, 30, 40], tolerance: 20, minArea: 1, maxArea: 100))
        }
    }

    func testDiffCentroidFindsWhatChanged() {
        let before = canvas([])
        let after = canvas([(CGRect(x: 200, y: 120, width: 30, height: 30), (250, 250, 250))])
        let reference = before.bytes.withUnsafeBytes {
            LumaGrid(BGRAView(base: $0.baseAddress!, width: before.w, height: before.h, bytesPerRow: before.bpr),
                     roi: CGRect(x: 0, y: 0, width: 300, height: 200), stride: 3)
        }
        after.bytes.withUnsafeBytes {
            let view = BGRAView(base: $0.baseAddress!, width: after.w, height: after.h, bytesPerRow: after.bpr)
            let hit = DiffCentroidDetector.detect(view, reference: reference, threshold: 28, minArea: 50, maxArea: 100_000)
            XCTAssertEqual(hit?.point.x ?? 0, 214, accuracy: 3)
            XCTAssertEqual(hit?.point.y ?? 0, 134, accuracy: 3)
        }
        before.bytes.withUnsafeBytes {
            let view = BGRAView(base: $0.baseAddress!, width: before.w, height: before.h, bytesPerRow: before.bpr)
            XCTAssertNil(DiffCentroidDetector.detect(view, reference: reference, threshold: 28, minArea: 1, maxArea: 100_000))
        }
    }

    /// Live arena (Final verification): a target plus a smaller simultaneous change elsewhere put the global centroid in
    /// empty space between them (miss 73 px from a 50 px target). The largest connected change wins.
    func testDiffCentroidPicksLargestChangeNotTheMidpoint() {
        let roi = CGRect(x: 0, y: 0, width: 300, height: 200)
        let before = canvas([])
        let reference = before.bytes.withUnsafeBytes {
            LumaGrid(BGRAView(base: $0.baseAddress!, width: before.w, height: before.h, bytesPerRow: before.bpr), roi: roi, stride: 3)
        }
        func hit(_ squares: [(CGRect, (UInt8, UInt8, UInt8))]) -> Detection? {
            let c = canvas(squares)
            return c.bytes.withUnsafeBytes {
                DiffCentroidDetector.detect(BGRAView(base: $0.baseAddress!, width: c.w, height: c.h, bytesPerRow: c.bpr),
                                            reference: reference, threshold: 28, minArea: 50, maxArea: 100_000)
            }
        }
        // Target 40×40 at (200,120) + a 15×15 change (clock / spinner) at (20,20).
        let two = hit([(CGRect(x: 200, y: 120, width: 40, height: 40), (250, 250, 250)), (CGRect(x: 20, y: 20, width: 15, height: 15), (250, 250, 250))])
        XCTAssertEqual(two?.point.x ?? 0, 219, accuracy: 3)
        XCTAssertEqual(two?.point.y ?? 0, 139, accuracy: 3)
        XCTAssertLessThanOrEqual(two?.bounds.width ?? 999, 45, "bounds are the chosen cluster's")
        // A hollow ring is one connected change: centre of the ring, not a fragment.
        let ring = hit([(CGRect(x: 100, y: 60, width: 60, height: 60), (250, 250, 250)), (CGRect(x: 106, y: 66, width: 48, height: 48), (100, 100, 100))])
        XCTAssertEqual(ring?.point.x ?? 0, 129, accuracy: 3)
        XCTAssertEqual(ring?.point.y ?? 0, 89, accuracy: 3)
        // Area limits apply to the chosen change: the 15×15 alone is under minArea 400.
        let small = canvas([(CGRect(x: 20, y: 20, width: 15, height: 15), (250, 250, 250))])
        small.bytes.withUnsafeBytes {
            XCTAssertNil(DiffCentroidDetector.detect(BGRAView(base: $0.baseAddress!, width: small.w, height: small.h, bytesPerRow: small.bpr),
                                                     reference: reference, threshold: 28, minArea: 400, maxArea: 100_000))
        }
    }

    /// Live arena (Final verification): after clicking a target, diff_centroid re-baselines on a frame that still shows
    /// it; its disappearance then read as a new change and the engine clicked the empty spot. A change that only
    /// returns the region to the pre-click reference is a reversion; a new target at the same spot is not.
    func testDiffReversionToPreActionReference() {
        let roi = CGRect(x: 0, y: 0, width: 300, height: 200)
        let target = CGRect(x: 200, y: 120, width: 30, height: 30)
        func grid(_ c: (bytes: [UInt8], w: Int, h: Int, bpr: Int)) -> LumaGrid {
            c.bytes.withUnsafeBytes { LumaGrid(BGRAView(base: $0.baseAddress!, width: c.w, height: c.h, bytesPerRow: c.bpr), roi: roi, stride: 3) }
        }
        let clean = canvas([])
        let shown = canvas([(target, (250, 250, 250))])
        let preAction = grid(clean)       // reference that detected the target we clicked
        let postAction = grid(shown)      // re-baseline: the target was still on screen
        // Target vanishes: a change vs the post-action baseline, but the region is back to the pre-action reference.
        clean.bytes.withUnsafeBytes {
            let view = BGRAView(base: $0.baseAddress!, width: clean.w, height: clean.h, bytesPerRow: clean.bpr)
            let change = DiffCentroidDetector.detect(view, reference: postAction, threshold: 28, minArea: 50, maxArea: 100_000)
            XCTAssertNotNil(change, "disappearance is a diff vs the post-action baseline")
            XCTAssertTrue(DiffCentroidDetector.reverts(view, to: preAction, within: change!.bounds, threshold: 28))
        }
        // A different target at the same spot (mole from the same hole): differs from both references → real.
        let mole = canvas([(target, (10, 10, 10))])
        mole.bytes.withUnsafeBytes {
            let view = BGRAView(base: $0.baseAddress!, width: mole.w, height: mole.h, bytesPerRow: mole.bpr)
            let change = DiffCentroidDetector.detect(view, reference: grid(clean), threshold: 28, minArea: 50, maxArea: 100_000)
            XCTAssertNotNil(change)
            XCTAssertFalse(DiffCentroidDetector.reverts(view, to: preAction, within: change!.bounds, threshold: 28))
        }
        // Degenerate bounds (outside the grid) never count as a reversion.
        shown.bytes.withUnsafeBytes {
            let view = BGRAView(base: $0.baseAddress!, width: shown.w, height: shown.h, bytesPerRow: shown.bpr)
            XCTAssertFalse(DiffCentroidDetector.reverts(view, to: preAction, within: CGRect(x: 900, y: 900, width: 5, height: 5), threshold: 28))
        }
    }

    func testTemplateMatchFindsMovedPattern() throws {
        // A two-tone "button" captured at one place, then searched for after it moved.
        let pattern: [(CGRect, (UInt8, UInt8, UInt8))] = [(CGRect(x: 40, y: 40, width: 40, height: 24), (20, 20, 20)),
                                                          (CGRect(x: 50, y: 48, width: 20, height: 8), (240, 240, 240))]
        let basis = canvas(pattern)
        let template = try XCTUnwrap(basis.bytes.withUnsafeBytes {
            TemplateMatcher(BGRAView(base: $0.baseAddress!, width: basis.w, height: basis.h, bytesPerRow: basis.bpr),
                            rect: CGRect(x: 40, y: 40, width: 40, height: 24))
        })
        let moved = canvas(pattern.map { (rect, color) in (rect.offsetBy(dx: 160, dy: 100), color) })
        moved.bytes.withUnsafeBytes {
            let view = BGRAView(base: $0.baseAddress!, width: moved.w, height: moved.h, bytesPerRow: moved.bpr)
            let hit = template.detect(view, roi: view.bounds, maxMeanDiff: 24)
            XCTAssertEqual(hit?.point.x ?? 0, 220, accuracy: Double(template.factor) + 1)
            XCTAssertEqual(hit?.point.y ?? 0, 152, accuracy: Double(template.factor) + 1)
        }
        let blank = canvas([])
        blank.bytes.withUnsafeBytes {
            let view = BGRAView(base: $0.baseAddress!, width: blank.w, height: blank.h, bytesPerRow: blank.bpr)
            XCTAssertNil(template.detect(view, roi: view.bounds, maxMeanDiff: 24), "absent pattern must not match")
        }
    }
}

// MARK: - Chromium AX + pacing + clock

final class ChromiumAndPacingTests: XCTestCase {
    func testChromiumKinds() {
        XCTAssertEqual(ChromiumAccessibility.kind(bundleId: "com.google.Chrome", frameworkNames: []), .chromiumBrowser)
        XCTAssertEqual(ChromiumAccessibility.kind(bundleId: "com.google.Chrome.app.hipjphnfhfibeeiapkgemmndcdnonebh", frameworkNames: []),
                       .chromiumBrowser, "installed web app shim")
        XCTAssertEqual(ChromiumAccessibility.kind(bundleId: "com.tinyspeck.slackmacgap", frameworkNames: []), .electron)
        XCTAssertEqual(ChromiumAccessibility.kind(bundleId: "com.example.unknown", frameworkNames: ["Electron Framework.framework"]), .electron)
        XCTAssertEqual(ChromiumAccessibility.kind(bundleId: "com.spotify.client", frameworkNames: []), .electron)
        XCTAssertEqual(ChromiumAccessibility.kind(bundleId: "com.apple.iCal", frameworkNames: ["Sparkle.framework"]), .native)
        XCTAssertEqual(ChromiumAccessibility.attributes(for: .native), [])
        XCTAssertEqual(ChromiumAccessibility.attributes(for: .electron).first, "AXManualAccessibility",
                       "AXEnhancedUserInterface only as fallback (window animation side effects)")
    }

    func testFastestPacingTargets() {
        let fastest = ExecutionPacing.forSpeed(.fastest)
        XCTAssertEqual(fastest.cursorAnimation, 0, "warp")
        XCTAssertLessThanOrEqual(fastest.clickHover + fastest.clickHold, 0.010, "click→mouseDown ≤ ~12 ms")
        XCTAssertLessThanOrEqual(fastest.chordHold, 0.008)
        XCTAssertLessThan(fastest.multiClickGap, 0.25, "inside the double-click interval")
        let normal = ExecutionPacing.forSpeed(.normal)
        XCTAssertGreaterThan(normal.cursorAnimation, 0, "Normal still glides")
        XCTAssertGreaterThanOrEqual(normal.clickHold, 0.010)
        XCTAssertLessThanOrEqual(normal.cursorAnimation + normal.clickHover + normal.clickHold, 0.085, "Normal click ≈ 75–85 ms")
    }

    func testPastePolicy() {
        let ascii40 = String(repeating: "a", count: 40)
        XCTAssertTrue(InputPolicy.shouldPaste(ascii40, speed: .fastest))
        XCTAssertFalse(InputPolicy.shouldPaste(String(repeating: "a", count: 39), speed: .fastest), "short text types faster")
        XCTAssertFalse(InputPolicy.shouldPaste(ascii40, speed: .normal))
        XCTAssertFalse(InputPolicy.shouldPaste(String(repeating: "é", count: 60), speed: .fastest), "non-ASCII types")
        XCTAssertFalse(InputPolicy.shouldPaste(String(repeating: "a", count: 50) + "\n", speed: .fastest), "newline types (Return)")
        XCTAssertTrue(InputPolicy.shouldPaste(String(repeating: "é", count: 81), speed: .normal), "any text > 80")
        XCTAssertEqual(ExecutionPacing.forSpeed(.fastest).speed, .fastest)
        XCTAssertEqual(ExecutionPacing.forSpeed(.normal).speed, .normal)
    }

    func testMachClockMonotonicAndConsistent() {
        let a = MachClock.nowNs()
        let b = DispatchTime.now().uptimeNanoseconds
        let c = MachClock.nowNs()
        XCTAssertLessThanOrEqual(a, c)
        XCTAssertLessThan(abs(Int64(bitPattern: b &- a)), 5_000_000, "same timebase as DispatchTime")
        let past = MachClock.ns(for: Date().addingTimeInterval(-0.5))
        XCTAssertEqual(Double(c &- past) / 1e9, 0.5, accuracy: 0.05)
    }
}

final class ProtectedFrontmostTests: XCTestCase {
    func testSystemAuthUIIsProtected() {
        XCTAssertTrue(InputPolicy.isProtectedFrontmost(bundleId: "com.apple.SecurityAgent"))
        XCTAssertTrue(InputPolicy.isProtectedFrontmost(bundleId: "com.apple.loginwindow"))
        XCTAssertFalse(InputPolicy.isProtectedFrontmost(bundleId: "com.apple.iCal"))
        XCTAssertFalse(InputPolicy.isProtectedFrontmost(bundleId: nil))
    }
}

final class JPEGEncoderChoiceTests: XCTestCase {
    func testVideoToolboxOnlyWhereItHonoursQuality() {
        // VT JPEG quality is two-level on M4 Max (≥0.60 ≈ ImageIO q65): only q63–67 may use it.
        XCTAssertTrue(JPEGEncoderChoice.prefersVideoToolbox(quality: 65))
        XCTAssertFalse(JPEGEncoderChoice.prefersVideoToolbox(quality: 60))
        XCTAssertFalse(JPEGEncoderChoice.prefersVideoToolbox(quality: 75))
        XCTAssertFalse(JPEGEncoderChoice.prefersVideoToolbox(quality: 55))
    }
}
