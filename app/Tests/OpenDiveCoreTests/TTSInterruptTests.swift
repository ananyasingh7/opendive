// ABOUTME: v0.0.2 voice-response tests: tts_enabled wire fields, audio.interrupt payloads, echo-gate interrupt (no tail),
// ABOUTME: adaptive voice barge-in over speaker bleed, and the latch that drops in-flight TTS after a user interrupt.

import Foundation
import OpenDiveCore
import XCTest

final class TTSInterruptTests: XCTestCase {
    private func object(_ value: some Encodable) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }

    // MARK: Wire

    func testSessionStartCarriesTTSEnabled() throws {
        let display = DisplayDescriptor(id: 1, name: "D", width: 10, height: 10, scale: 1)
        let on = try object(SessionStartPayload(mode: .act, speed: .normal, display: display, pttEnabled: false, ttsEnabled: true))
        XCTAssertEqual(on["tts_enabled"] as? Bool, true)
        let off = try object(SessionStartPayload(mode: .act, speed: .normal, display: display, pttEnabled: false, ttsEnabled: false))
        XCTAssertEqual(off["tts_enabled"] as? Bool, false)
        // Omitted when unset (backward compatible: daemon default is true).
        let legacy = try object(SessionStartPayload(mode: .act, speed: .normal, display: display, pttEnabled: false))
        XCTAssertNil(legacy["tts_enabled"])
    }

    func testConfigUpdateTTSOnlyIsMinimal() throws {
        let p = try object(SessionConfigUpdatePayload(ttsEnabled: false))
        XCTAssertEqual(p.count, 1)
        XCTAssertEqual(p["tts_enabled"] as? Bool, false)
    }

    func testAudioInterruptEnvelopeMatchesContract() throws {
        XCTAssertEqual(MessageType.audioInterrupt, "audio.interrupt")
        XCTAssertEqual(AudioInterruptReason.allCases.map(\.rawValue), ["user_click", "user_hotkey", "tts_muted", "user_barge_in"])
        let text = try EnvelopeCodec.encode(type: MessageType.audioInterrupt, payload: AudioInterruptPayload(reason: .userClick))
        let decoded = try EnvelopeCodec.payload(AudioInterruptPayload.self, from: text)
        XCTAssertEqual(decoded.reason, .userClick)
        XCTAssertTrue(text.contains(#""reason":"user_click""#))
    }

    // MARK: Echo gate

    func testUserInterruptOpensMicWithoutTail() {
        let t0 = Date()
        var gate = TTSEchoGate()
        let epoch = gate.scheduled(duration: 2, at: t0)
        XCTAssertTrue(gate.isGating(at: t0.addingTimeInterval(0.1)))

        // Barge-in flush keeps the decay tail …
        var flushed = gate
        flushed.flushed(at: t0.addingTimeInterval(0.2))
        XCTAssertTrue(flushed.isGating(at: t0.addingTimeInterval(0.25)))

        // … a deliberate user interrupt does not: the mic is live on the very next block.
        gate.interrupted()
        XCTAssertFalse(gate.isGating(at: t0.addingTimeInterval(0.2001)))
        XCTAssertFalse(gate.isPlaying(at: t0.addingTimeInterval(0.2001)))
        // Late completion callbacks from the cancelled buffers are ignored.
        gate.playedBack(epoch: epoch, at: t0.addingTimeInterval(0.3))
        XCTAssertFalse(gate.isGating(at: t0.addingTimeInterval(0.3)))
    }

    // MARK: Barge-in

    /// 30 Hz blocks of `rms` from `start` for `seconds`; returns the time barge-in fired, if it did.
    private func feed(_ d: inout BargeInDetector, rms: (Double) -> Float, from start: Double, seconds: Double) -> Double? {
        var t = start
        while t < start + seconds {
            if d.observeGated(rms: rms(t), now: t) { return t }
            t += 1.0 / 30
        }
        return nil
    }

    func testSpeakerBleedNeverTriggers() {
        var d = BargeInDetector()
        // AirPods leakage into a desk mic, fluctuating with the TTS envelope (incl. loud syllables).
        let fired = feed(&d, rms: { t in 0.006 + 0.004 * Float(sin(t * 9)) + (Int(t * 7) % 5 == 0 ? 0.01 : 0) },
                         from: 0, seconds: 20)
        XCTAssertNil(fired, "bleed must never barge in (would recreate the AirPods echo loop)")
        XCTAssertGreaterThan(d.bleedLevel, 0.003)
    }

    func testLoudBleedRaisesThresholdAdaptively() {
        var d = BargeInDetector()
        // Laptop speakers without AEC: strong bleed of ~0.05 — above the absolute floor.
        XCTAssertNil(feed(&d, rms: { t in 0.05 + 0.01 * Float(sin(t * 11)) }, from: 0, seconds: 5))
        XCTAssertGreaterThan(d.threshold, 0.12)
        // The user talking clearly over it still wins.
        XCTAssertNotNil(feed(&d, rms: { _ in 0.4 }, from: 5, seconds: 1))
    }

    func testSustainedUserSpeechFiresOnceWithinHalfASecond() {
        var d = BargeInDetector()
        XCTAssertNil(feed(&d, rms: { _ in 0.006 }, from: 0, seconds: 1))
        // Speech with natural syllable dips.
        let speech: (Double) -> Float = { t in Int(t * 30) % 6 == 0 ? 0.02 : 0.12 }
        let fired = feed(&d, rms: speech, from: 1, seconds: 2)
        XCTAssertNotNil(fired)
        XCTAssertLessThan(fired! - 1, 0.5, "barge-in latency")
        // Only once per gated stretch.
        XCTAssertNil(feed(&d, rms: speech, from: 3, seconds: 1))
        d.gateOpened()
        XCTAssertNotNil(feed(&d, rms: speech, from: 10, seconds: 2), "re-arms for the next reply")
    }

    func testShortTransientsDoNotFire() {
        var d = BargeInDetector()
        XCTAssertNil(feed(&d, rms: { _ in 0.006 }, from: 0, seconds: 1))
        // A cough / desk knock: 150 ms loud, then quiet.
        XCTAssertNil(feed(&d, rms: { t in t < 1.15 ? 0.3 : 0.006 }, from: 1, seconds: 2))
    }

    func testWarmupBlocksInstantFire() {
        var d = BargeInDetector()
        // Loud from the very first block (user was already talking): needs warm-up + sustain, not 0 ms.
        let fired = feed(&d, rms: { _ in 0.3 }, from: 0, seconds: 1)
        XCTAssertNotNil(fired)
        XCTAssertGreaterThanOrEqual(fired!, d.warmup - 1e-9)
    }

    // MARK: Interrupt latch

    func testLatchDropsInFlightChunksUntilQuiet() {
        var latch = TTSInterruptLatch()
        XCTAssertTrue(latch.admit(now: 0))
        latch.interrupt(now: 1.0)
        XCTAssertFalse(latch.admit(now: 1.05))
        XCTAssertFalse(latch.admit(now: 1.25)) // daemon still flushing the old reply
        XCTAssertFalse(latch.admit(now: 1.5))
        XCTAssertTrue(latch.isLatched)
        // Next reply arrives after STT + LLM: plays.
        XCTAssertTrue(latch.admit(now: 1.5 + TTSInterruptLatch.quietGap + 0.5))
        XCTAssertFalse(latch.isLatched)
        XCTAssertTrue(latch.admit(now: 3))
    }
}

final class PreRollRingTests: XCTestCase {
    private func ordered(_ ring: PreRollRing) -> [Float] {
        ring.withOrderedRuns { a, b in Array(a) + Array(b) }
    }

    func testKeepsNewestSamplesInOrderAcrossWrap() {
        var ring = PreRollRing(capacity: 5)
        [1, 2, 3].map(Float.init).withUnsafeBufferPointer { ring.write($0) }
        XCTAssertEqual(ordered(ring), [1, 2, 3])
        [4, 5, 6, 7].map(Float.init).withUnsafeBufferPointer { ring.write($0) }
        XCTAssertEqual(ordered(ring), [3, 4, 5, 6, 7])
        (10...20).map(Float.init).withUnsafeBufferPointer { ring.write($0) }
        XCTAssertEqual(ordered(ring), [16, 17, 18, 19, 20])
        ring.clear()
        XCTAssertEqual(ordered(ring), [])
    }
}
