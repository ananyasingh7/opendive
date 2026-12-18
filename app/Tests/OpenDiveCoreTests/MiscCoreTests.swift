// ABOUTME: Tests PCM conversion/chunking, perceptual diff, annotation TTL store, key map, guide lock, hotkey, telemetry.
// ABOUTME: Small focused cases for the remaining pure OpenDiveCore modules.

import CoreGraphics
import XCTest
@testable import OpenDiveCore

final class PCMTests: XCTestCase {
    func testInt16LittleEndianAndClamping() {
        let data = PCMCodec.int16LEData(from: [0, 1, -1, 2, 0.5])
        XCTAssertEqual([UInt8](data), [0x00, 0x00, 0xFF, 0x7F, 0x00, 0x80, 0xFF, 0x7F, 0xFF, 0x3F])
    }

    func testFloat32LEDecode() {
        var bytes = Data()
        for f: Float in [0.25, -1] { withUnsafeBytes(of: f.bitPattern.littleEndian) { bytes.append(contentsOf: $0) } }
        bytes.append(0x01) // partial trailing byte dropped
        XCTAssertEqual(PCMCodec.floatSamples(fromFloat32LE: bytes), [0.25, -1])
    }

    func testChunkerEmits512SampleChunks() {
        var chunker = MicChunker()
        XCTAssertTrue(chunker.append([Float](repeating: 0.1, count: 500)).isEmpty)
        let chunks = chunker.append([Float](repeating: 0.1, count: 600))
        XCTAssertEqual(chunks.count, 2)
        XCTAssertTrue(chunks.allSatisfy { $0.count == PCMCodec.micChunkBytes })
        XCTAssertEqual(chunker.pendingSampleCount, 76)
        XCTAssertEqual(chunker.flush()?.count, 1024)
        XCTAssertNil(chunker.flush())
    }

    func testRMS() {
        XCTAssertEqual(PCMCodec.rms([]), 0)
        XCTAssertEqual(PCMCodec.rms([1, -1, 1, -1]), 1, accuracy: 1e-6)
    }
}

final class PerceptualDiffTests: XCTestCase {
    private func solid(_ value: UInt8, width: Int = 320, height: Int = 180) -> LuminanceThumbnail {
        var buf = [UInt8](repeating: 255, count: width * height * 4)
        for i in stride(from: 0, to: buf.count, by: 4) { buf[i] = value; buf[i + 1] = value; buf[i + 2] = value }
        return buf.withUnsafeBytes { LuminanceThumbnail.fromBGRA(base: $0.baseAddress!, width: width, height: height, bytesPerRow: width * 4) }
    }

    func testIdenticalFramesDoNotTrigger() {
        var gate = PerceptualDiffGate()
        XCTAssertTrue(gate.evaluate(solid(100)), "first frame always dispatches")
        XCTAssertFalse(gate.evaluate(solid(100)))
        XCTAssertFalse(gate.evaluate(solid(102)), "tiny global shift is noise")
        XCTAssertTrue(gate.evaluate(solid(160)))
    }

    func testLocalizedChangeDetected() {
        let a = solid(40)
        var samples = a.samples
        for i in 0..<(64 * 6) { samples[i] = 240 } // top 6 rows change (a menu opening)
        let b = LuminanceThumbnail(samples: samples)
        XCTAssertGreaterThan(a.meanSquaredError(to: b), 0.0004)
        XCTAssertEqual(a.changedFraction(to: b), 6.0 / 36.0, accuracy: 1e-9)
    }

    func testThumbnailSizeAndLuma() {
        let t = solid(200)
        XCTAssertEqual(t.samples.count, 64 * 36)
        XCTAssertTrue(t.samples.allSatisfy { abs(Int($0) - 200) <= 1 })
    }
}

final class AnnotationStoreTests: XCTestCase {
    private func payload(_ id: String, ttl: Int?, kind: String = "callout") -> OverlayAnnotationPayload {
        OverlayAnnotationPayload(id: id, kind: kind, ttlMs: ttl,
                                 data: .object(["pos": .array([.number(10), .number(20)]), "text": .string("Hi"), "style": .string("step")]))
    }

    func testTTLExpiry() throws {
        var store = AnnotationStore()
        store.upsert(try Annotation.decode(payload("a", ttl: 1000), now: 0))
        store.upsert(try Annotation.decode(payload("b", ttl: nil), now: 0))
        XCTAssertEqual(store.nextExpiry, 1.0)
        XCTAssertEqual(store.expire(now: 0.999), [])
        XCTAssertEqual(store.expire(now: 1.0), ["a"])
        XCTAssertEqual(store.items.map(\.id), ["b"])
        XCTAssertNil(store.nextExpiry)
    }

    func testUpsertKeepsOrderAndClearSemantics() throws {
        var store = AnnotationStore()
        for id in ["a", "b", "c"] { store.upsert(try Annotation.decode(payload(id, ttl: nil), now: 0)) }
        store.upsert(try Annotation.decode(payload("b", ttl: 500), now: 1))
        XCTAssertEqual(store.items.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(store.items[1].expiresAt, 1.5)
        store.clear(ids: ["a", "zzz"])
        XCTAssertEqual(store.items.map(\.id), ["b", "c"])
        store.clear(ids: [])
        XCTAssertTrue(store.items.isEmpty)
    }

    func testDecodeAllKinds() throws {
        let draw = OverlayAnnotationPayload(id: "d", kind: "draw", ttlMs: 0, data: .object([
            "strokes": .array([.object(["points": .array([.array([.number(1), .number(2)]), .array([.number(3), .number(4)])]), "color": .string("amber"), "width": .number(2.5)])]),
        ]))
        let annotation = try Annotation.decode(draw, now: 0)
        XCTAssertNil(annotation.expiresAt, "ttl 0 means persistent")
        XCTAssertThrowsError(try Annotation.decode(payload("x", ttl: nil, kind: "laser"), now: 0))

        let spotlight = OverlayAnnotationPayload(id: "s", kind: "highlight", ttlMs: nil, data: .object([
            "shape": .string("spotlight"), "bounds": .array([.number(1), .number(1), .number(2), .number(2)]),
        ]))
        var store = AnnotationStore()
        store.upsert(try Annotation.decode(spotlight, now: 0))
        XCTAssertTrue(store.hasSpotlight)
    }

    func testDiagramOrderingFollowsEdges() {
        let diagram = DiagramData(pos: [0, 0], title: "Export flow",
                                  nodes: [DiagramNode(id: "n3", label: "Export", highlight: nil),
                                          DiagramNode(id: "n1", label: "Select", highlight: nil),
                                          DiagramNode(id: "n2", label: "Blend", highlight: true),
                                          DiagramNode(id: "x", label: "Orphan", highlight: nil)],
                                  edges: [DiagramEdge(from: "n1", to: "n2", label: ""), DiagramEdge(from: "n2", to: "n3", label: "then")])
        XCTAssertEqual(diagram.orderedNodes.map(\.id), ["n1", "n2", "n3", "x"])
        XCTAssertEqual(diagram.edgeLabel(from: "n2", to: "n3"), "then")
        XCTAssertNil(diagram.edgeLabel(from: "n1", to: "n2"))
    }

    func testCatmullRomPassesThroughControlPoints() {
        let pts = [CGPoint(x: 0, y: 0), CGPoint(x: 10, y: 10), CGPoint(x: 20, y: 0)]
        let out = CatmullRom.interpolate(pts, segmentsPerSpan: 4)
        XCTAssertEqual(out.count, 9)
        XCTAssertEqual(out.first, pts[0])
        XCTAssertEqual(out[4].x, 10, accuracy: 1e-9)
        XCTAssertEqual(out[4].y, 10, accuracy: 1e-9)
        XCTAssertEqual(out.last!.x, 20, accuracy: 1e-9)
    }
}

final class InputPolicyTests: XCTestCase {
    func testGuideModeRefusesEveryActionTool() {
        for tool in ActionTool.allCases {
            XCTAssertFalse(InputPolicy.isAllowed(tool, mode: .guide), tool.rawValue)
            XCTAssertTrue(InputPolicy.isAllowed(tool, mode: .act), tool.rawValue)
        }
    }

    func testBatchValidation() {
        let action = ActionSpec(actionId: "a", tool: .wait, args: ActionArgs(ms: 100))
        XCTAssertEqual(InputPolicy.validate(ActionExecutePayload(batchId: "b", speed: nil, stopOnUiChange: nil, actions: [])), .empty)
        XCTAssertEqual(InputPolicy.validate(ActionExecutePayload(batchId: "b", speed: nil, stopOnUiChange: nil, actions: Array(repeating: action, count: 8))), .ok)
        XCTAssertEqual(InputPolicy.validate(ActionExecutePayload(batchId: "b", speed: nil, stopOnUiChange: nil, actions: Array(repeating: action, count: 9))), .tooMany(9))
    }

    func testWaitClamp() {
        XCTAssertEqual(InputPolicy.clampedWaitMs(5), 100)
        XCTAssertEqual(InputPolicy.clampedWaitMs(99999), 5000)
        XCTAssertEqual(InputPolicy.clampedWaitMs(nil), 500)
    }

    func testPacingMatchesSpec() {
        // Hill-climb: Normal glide 180 → 120 (Phase 2) → 55 ms (Phase 3); Fastest warps (no glide).
        XCTAssertEqual(ExecutionPacing.forSpeed(.normal).cursorAnimation, 0.055)
        XCTAssertEqual(ExecutionPacing.forSpeed(.fastest).cursorAnimation, 0)
        XCTAssertEqual(ExecutionPacing.forSpeed(.normal).settle, 0.150)
        XCTAssertEqual(ExecutionPacing.forSpeed(.fastest).settle, 0.050)
    }

    func testKeyMapChords() throws {
        XCTAssertEqual(try KeyMap.chord(["cmd", "k"]), KeyChord(keyCode: 40, modifiers: .command))
        XCTAssertEqual(try KeyMap.chord(["Shift", "Opt", "return"]), KeyChord(keyCode: 36, modifiers: [.shift, .option]))
        XCTAssertEqual(try KeyMap.chord(["f12"]).keyCode, 111)
        XCTAssertEqual(try KeyMap.chord(["escape"]).keyCode, 53)
        XCTAssertEqual(try KeyMap.chord(["ctrl"]), KeyChord(keyCode: nil, modifiers: .control))
        XCTAssertThrowsError(try KeyMap.chord(["hyper", "k"]))
        XCTAssertThrowsError(try KeyMap.chord([]))
    }
}

final class HotkeyAndTelemetryTests: XCTestCase {
    func testDefaultHotkeyIsOptionShiftSpace() {
        // ⌥ + Space until 2026-12-15 (clashed with ChatGPT's launcher); see HotkeyConflictTests.
        XCTAssertEqual(HotkeySpec.default.displayString, "⌥ ⇧ + Space")
        XCTAssertTrue(HotkeySpec.default.isValid)
        XCTAssertFalse(HotkeySpec(keyCode: 0, carbonModifiers: HotkeySpec.carbonShift).isValid)
        XCTAssertEqual(HotkeySpec(keyCode: 40, carbonModifiers: HotkeySpec.carbonControl | HotkeySpec.carbonShift).displayString, "⌃ ⇧ + K")
    }

    func testHotkeyCodableRoundTrip() throws {
        let data = try JSONEncoder().encode(HotkeySpec.default)
        XCTAssertEqual(try JSONDecoder().decode(HotkeySpec.self, from: data), .default)
    }

    func testTelemetryLinesMatchMockup() {
        var t = TelemetrySnapshot()
        t.merge(TelemetryPayload(promptTokens: 1420, completionTokens: 184, cachedTokens: 1150, sessionCostUsd: 0.0004, ttftMs: 340))
        XCTAssertEqual(t.tokensLine, "Tokens: 1,420 in · 184 out (81% cached)")
        XCTAssertEqual(t.costLine, "Est. $0.0004 · 340 ms TTFT")
        t.merge(TelemetryPayload(completionTokens: 200))
        XCTAssertEqual(t.promptTokens, 1420, "partial updates keep other fields")
        XCTAssertEqual(t.completionTokens, 200)
    }
}
