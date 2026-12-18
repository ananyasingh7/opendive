// ABOUTME: Batch 1 "never stop silently" tests: every daemon turn-end reason (TTS on and muted) → the caption / orb cue,
// ABOUTME: caption lifetimes (question persists, stop 12 s, barge-in 6 s), and the forward-compatible state.changed fields.

import Foundation
import XCTest
@testable import OpenDiveCore

final class TurnEndNoticeTableTests: XCTestCase {
    /// Texts from the 2026-12-15 Freeform run (latest-app.jsonl).
    static let limitSummary = "Stopped at the 18-action limit in Freeform. I clicked 8 times and dragged 8 times but couldn't verify the result."
    static let question = "Before I build the US map: do you want a stylized drawn outline (pen/shape strokes), or labeled regions/sticky notes for states?"
    static let reply = "Done — the board is cleared."

    struct Row {
        let reason: String?
        var message: String?
        var needsInput: Bool?
        var assistant: String?
        let tts: Bool
        /// nil = no caption expected.
        let severity: TurnEndSeverity?
        let text: String?
        var hint: String?
        var hold: TimeInterval?
        var line: UInt = #line
    }

    let rows: [Row] = [
        // speech_finished: a question always shows and waits; a plain reply only when voice is off.
        Row(reason: "speech_finished", assistant: question, tts: false, severity: .question, text: question, hold: nil),
        Row(reason: "speech_finished", assistant: question, tts: true, severity: .question, text: question, hold: nil),
        Row(reason: "speech_finished", assistant: reply, tts: false, severity: .info, text: reply, hold: 12),
        Row(reason: "speech_finished", assistant: reply, tts: true, severity: nil, text: nil),
        Row(reason: "speech_finished", assistant: nil, tts: false, severity: .info, text: "Done.", hold: 12),
        Row(reason: "speech_finished", assistant: nil, tts: true, severity: nil, text: nil),
        // needs_input (reason or P23 flag) wins even without a question mark.
        Row(reason: "needs_input", assistant: "Pick a colour", tts: true, severity: .question, text: "Pick a colour", hold: nil),
        Row(reason: "needs_input", assistant: nil, tts: false, severity: .question, text: "Waiting for your answer.", hold: nil),
        Row(reason: "speech_finished", needsInput: true, assistant: "Pick a colour", tts: true, severity: .question,
            text: "Pick a colour", hold: nil),
        // action_limit: the daemon's own summary + the next step, both TTS states.
        Row(reason: "action_limit", assistant: limitSummary, tts: false, severity: .stopped, text: limitSummary,
            hint: "Say \u{201C}continue\u{201D} or add detail.", hold: 12),
        Row(reason: "action_limit", assistant: limitSummary, tts: true, severity: .stopped, text: limitSummary,
            hint: "Say \u{201C}continue\u{201D} or add detail.", hold: 12),
        Row(reason: "action_limit", assistant: nil, tts: true, severity: .stopped,
            text: "Stopped after reaching the step limit without confirming the result.",
            hint: "Say \u{201C}continue\u{201D} or add detail.", hold: 12),
        // P23 message is preferred over the transcript text.
        Row(reason: "action_limit", message: "Stopped after 18 steps.", assistant: limitSummary, tts: false, severity: .stopped,
            text: "Stopped after 18 steps.", hint: "Say \u{201C}continue\u{201D} or add detail.", hold: 12),
        // barge_in: brief, never the old reply.
        Row(reason: "barge_in", assistant: reply, tts: true, severity: .stopped, text: "Stopped — go ahead.", hold: 6),
        Row(reason: "barge_in", assistant: nil, tts: false, severity: .stopped, text: "Stopped — go ahead.", hold: 6),
        // Errors: never silent; earlier assistant text of the failed turn is not the explanation.
        Row(reason: "unexpected_error", assistant: nil, tts: false, severity: .error,
            text: "Something went wrong reaching the model. Say it again.", hold: 12),
        Row(reason: "unexpected_error", assistant: reply, tts: true, severity: .error,
            text: "Something went wrong reaching the model. Say it again.", hold: 12),
        Row(reason: "unexpected_error", message: "OpenRouter TLS error; retried once.", tts: true, severity: .error,
            text: "OpenRouter TLS error; retried once.", hold: 12),
        Row(reason: "network_error", tts: false, severity: .error,
            text: "Couldn't reach the model (network problem). Say it again.", hold: 12),
        Row(reason: "model_error", tts: true, severity: .error, text: "The model returned an error. Try again or rephrase.", hold: 12),
        Row(reason: "request_failed", tts: false, severity: .error, text: "The request to the model failed. Say it again.", hold: 12),
        Row(reason: nil, tts: true, severity: .error, text: "Something went wrong reaching the model. Say it again.", hold: 12),
        Row(reason: "off_target_limit", tts: false, severity: .stopped,
            text: "Stopped: clicks kept landing outside the app's window.", hint: "Bring the app to the front, then try again.", hold: 12),
        // Unknown reasons are named, not dropped.
        Row(reason: "quota_paused", tts: true, severity: .stopped,
            text: "Stopped (quota paused). Say it again or add detail.", hold: 12),
        Row(reason: "quota_paused", assistant: "You hit your $5 cap.", tts: false, severity: .stopped,
            text: "You hit your $5 cap.", hold: 12),
    ]

    func testEveryReasonInBothTTSStates() {
        for row in rows {
            let notice = TurnEndNotice.make(rawReason: row.reason, message: row.message, needsInput: row.needsInput,
                                            assistantText: row.assistant, ttsEnabled: row.tts)
            XCTAssertEqual(notice?.severity, row.severity, "severity", line: row.line)
            XCTAssertEqual(notice?.text, row.text, "text", line: row.line)
            XCTAssertEqual(notice?.hint, row.hint, "hint", line: row.line)
            if row.severity != nil { XCTAssertEqual(notice?.hold, row.hold, "hold", line: row.line) }
        }
    }

    func testEveryKnownReasonHasACaptionWhenTTSIsMuted() {
        for raw in ["speech_finished", "needs_input", "action_limit", "barge_in", "off_target_limit", "network_error",
                    "model_error", "request_failed", "unexpected_error", "whatever_new", ""] {
            let notice = TurnEndNotice.make(rawReason: raw, message: nil, needsInput: nil, assistantText: nil, ttsEnabled: false)
            XCTAssertNotNil(notice, raw)
            XCTAssertFalse(notice?.text.isEmpty ?? true, raw)
        }
    }

    func testQuestionDetection() {
        XCTAssertTrue(TurnEndNotice.isQuestion("Outline or regions? Also, clear the board?"))
        XCTAssertTrue(TurnEndNotice.isQuestion("Which one (A or B?)"))
        XCTAssertTrue(TurnEndNotice.isQuestion("Did you mean \u{201C}Freeform?\u{201D}"))
        XCTAssertFalse(TurnEndNotice.isQuestion("Opened https://example.com/search?q=maps for you."))
        XCTAssertFalse(TurnEndNotice.isQuestion("Done."))
    }

    func testReasonParsingIsCaseAndWhitespaceTolerant() {
        XCTAssertEqual(TurnEndReason(raw: " ACTION_LIMIT "), .actionLimit)
        XCTAssertEqual(TurnEndReason(raw: "user_barge_in"), .bargeIn)
        XCTAssertEqual(TurnEndReason(raw: "turn_complete"), .finished)
        XCTAssertEqual(TurnEndReason(raw: "Something_New"), .other("something_new"))
    }
}

final class TurnEndCaptionTests: XCTestCase {
    let t0 = Date(timeIntervalSinceReferenceDate: 1_000_000)
    func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    func notice(_ reason: String, _ text: String? = nil, tts: Bool = false) -> TurnEndNotice? {
        TurnEndNotice.make(rawReason: reason, message: nil, needsInput: nil, assistantText: text, ttsEnabled: tts)
    }

    /// The 22:16:49 bug: the question replaced by an echo of the user's own words.
    func testQuestionReplacesTheHeardEchoAndWaitsForTheUser() {
        var tracker = VoiceCaptionTracker()
        tracker.observeTranscript(text: "In the freeform app, let's build a map of the United States.", final: true, at: at(0))
        XCTAssertEqual(tracker.caption(at: at(0.5), state: .thinking),
                       .working(status: WorkingStatus.thinking, heard: "In the freeform app, let's build a map of the United States."))
        tracker.observeTurnEnd(notice("speech_finished", TurnEndNoticeTableTests.question), at: at(1))
        XCTAssertEqual(tracker.caption(at: at(1), state: .listening), .needsYou(TurnEndNoticeTableTests.question))
        XCTAssertEqual(tracker.caption(at: at(120), state: .listening), .needsYou(TurnEndNoticeTableTests.question),
                       "a question never times out")
        XCTAssertEqual(tracker.caption(at: at(120), state: .listening).turnEndSeverity, .question)
    }

    func testStopAndErrorNoticesHoldTwelveSecondsBargeInSix() {
        var tracker = VoiceCaptionTracker()
        tracker.observeTurnEnd(notice("action_limit", TurnEndNoticeTableTests.limitSummary), at: at(0))
        guard case .stopped(.actionLimit, TurnEndNoticeTableTests.limitSummary, let hint?, nil) = tracker.caption(at: at(11.9), state: .listening) else {
            return XCTFail("action_limit notice missing")
        }
        XCTAssertTrue(hint.contains("continue"))
        XCTAssertEqual(tracker.caption(at: at(12.1), state: .listening), .hidden)

        tracker.observeTurnEnd(notice("unexpected_error"), at: at(20))
        XCTAssertEqual(tracker.caption(at: at(31), state: .listening).turnEndSeverity, .error)
        XCTAssertEqual(tracker.caption(at: at(32.1), state: .listening), .hidden)

        tracker.observeTurnEnd(notice("barge_in"), at: at(40))
        XCTAssertEqual(tracker.caption(at: at(45.9), state: .listening),
                       .stopped(reason: .bargeIn, text: "Stopped — go ahead.", hint: nil))
        XCTAssertEqual(tracker.caption(at: at(46.1), state: .listening), .hidden)
    }

    func testDaemonPlaceholderKeepsTheNoticeRealWordsReplaceIt() {
        var tracker = VoiceCaptionTracker()
        tracker.observeTurnEnd(notice("barge_in"), at: at(0))
        // Right after barge_in the daemon sends a "Listening…" partial (22:16:27.409).
        tracker.observeTranscript(text: "Listening…", final: false, at: at(0.01))
        XCTAssertEqual(tracker.caption(at: at(0.1), state: .listening),
                       .stopped(reason: .bargeIn, text: "Stopped — go ahead.", hint: nil))
        tracker.observeTranscript(text: "okay so let's build", final: false, at: at(1))
        XCTAssertEqual(tracker.caption(at: at(1.1), state: .listening), .transcribing("okay so let's build"))
        XCTAssertNil(tracker.activeTurnEnd)
    }

    func testFinalTranscriptNewTurnAndDismissClearTheNotice() {
        var tracker = VoiceCaptionTracker()
        tracker.observeTurnEnd(notice("speech_finished", "Which colour?"), at: at(0))
        tracker.observeTranscript(text: "blue", final: true, at: at(1))
        XCTAssertEqual(tracker.caption(at: at(1.1), state: .listening), .heard("blue"))

        tracker.observeTurnEnd(notice("speech_finished", "Which colour?"), at: at(2))
        _ = tracker.caption(at: at(2.5), state: .thinking) // typed answer started a new turn
        XCTAssertEqual(tracker.caption(at: at(3), state: .listening), .hidden)

        tracker.observeTurnEnd(notice("action_limit"), at: at(4))
        tracker.dismissTurnEnd()
        XCTAssertEqual(tracker.caption(at: at(4.1), state: .listening), .hidden)
    }

    func testNoticeShowsEvenWithMicMutedAndHidesWhileWorking() {
        var tracker = VoiceCaptionTracker()
        tracker.muted = true
        tracker.observeTurnEnd(notice("network_error"), at: at(0))
        XCTAssertEqual(tracker.caption(at: at(1), state: .listening).turnEndSeverity, .error)
        XCTAssertEqual(tracker.caption(at: at(1), state: .idle), .hidden, "session ended")
    }

    func testNilNoticeClearsThePreviousOne() {
        var tracker = VoiceCaptionTracker()
        tracker.observeTurnEnd(notice("action_limit"), at: at(0))
        tracker.observeTurnEnd(notice("speech_finished", "ok", tts: true), at: at(1)) // heard aloud → nil
        XCTAssertEqual(tracker.caption(at: at(1.1), state: .listening), .hidden)
    }
}

final class TurnEndOrbMoodTests: XCTestCase {
    func testTurnEndCuesOnlyColourAQuietListeningOrb() {
        XCTAssertEqual(OrbMood.resolve(state: .listening, speaking: false, reflexActive: false, turnEnd: .question), .needsYou)
        XCTAssertEqual(OrbMood.resolve(state: .listening, speaking: false, reflexActive: false, turnEnd: .stopped), .stopped)
        XCTAssertEqual(OrbMood.resolve(state: .listening, speaking: false, reflexActive: false, turnEnd: .error), .error)
        XCTAssertEqual(OrbMood.resolve(state: .listening, speaking: false, reflexActive: false, turnEnd: .info), .listening)
        XCTAssertEqual(OrbMood.resolve(state: .listening, speaking: true, reflexActive: false, turnEnd: .question), .speaking)
        XCTAssertEqual(OrbMood.resolve(state: .thinking, speaking: false, reflexActive: false, turnEnd: .error), .thinking)
        XCTAssertEqual(OrbMood.resolve(state: .listening, speaking: false, reflexActive: true, turnEnd: .stopped), .acting)
        XCTAssertEqual(OrbMood.resolve(state: .idle, speaking: false, reflexActive: false, turnEnd: .error), .idle)
    }

    func testCaptionMapsToOrbSeverity() {
        XCTAssertEqual(VoiceCaption.needsYou("?").turnEndSeverity, .question)
        XCTAssertEqual(VoiceCaption.stopped(reason: .modelError, text: "x", hint: nil).turnEndSeverity, .error)
        XCTAssertEqual(VoiceCaption.stopped(reason: .actionLimit, text: "x", hint: nil).turnEndSeverity, .stopped)
        XCTAssertNil(VoiceCaption.heard("x").turnEndSeverity)
        XCTAssertTrue(VoiceCaption.needsYou("?").isTurnEndNotice)
        XCTAssertFalse(VoiceCaption.listening.isTurnEndNotice)
    }
}

final class StateChangedForwardCompatTests: XCTestCase {
    func testDecodesTodaysPayloadAndTheP23Fields() throws {
        let today = #"{"type":"state.changed","id":"a","ts":1,"payload":{"state":"LISTENING","previous":"THINKING","reason":"action_limit"}}"#
        let p = try EnvelopeCodec.payload(StateChangedPayload.self, from: today)
        XCTAssertEqual(p.reason, "action_limit")
        XCTAssertNil(p.message)
        XCTAssertNil(p.needsInput)

        let p23 = #"{"type":"state.changed","id":"b","ts":2,"payload":{"state":"LISTENING","previous":"THINKING","reason":"speech_finished","message":"Which colour?","needs_input":true,"future_field":7}}"#
        let q = try EnvelopeCodec.payload(StateChangedPayload.self, from: p23)
        XCTAssertEqual(q.message, "Which colour?")
        XCTAssertEqual(q.needsInput, true)
    }

    func testEncodingOmitsAbsentOptionalFields() throws {
        let data = try JSONEncoder().encode(StateChangedPayload(state: .listening, previous: .idle, reason: "session_started"))
        let json = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(json.contains("needs_input"))
        XCTAssertFalse(json.contains("message"))
    }
}
