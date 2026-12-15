// ABOUTME: Tests the mic resampler across real-world tap formats (AirPods HFP, 48 kHz stereo, int16) and the meter mapping.
// ABOUTME: Also covers the VoiceCaptionTracker state machine behind the Listening/Transcribing/Heard chip.

import AVFoundation
import XCTest
@testable import OpenDiveCore

final class MicResamplerTests: XCTestCase {
    /// Feeds 1 s of a 440 Hz sine (amplitude 0.5) in ~32 ms tap blocks; asserts ~16000 samples out with sine-level RMS.
    private func runSine(format: AVAudioFormat, file: StaticString = #filePath, line: UInt = #line) {
        guard let resampler = MicResampler(inputFormat: format) else {
            return XCTFail("no resampler for \(format)", file: file, line: line)
        }
        let rate = format.sampleRate
        let block = AVAudioFrameCount(max(256, rate * 0.032))
        var produced: [Float] = []
        var t = 0
        while Double(t) < rate {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: block)!
            buffer.frameLength = block
            let channels = Int(format.channelCount)
            for i in 0..<Int(block) {
                let value = Float(sin(2 * Double.pi * 440 * Double(t + i) / rate) * 0.5)
                for c in 0..<channels {
                    if format.commonFormat == .pcmFormatInt16 {
                        buffer.int16ChannelData![0][i * channels + c] = Int16(value * 32767)
                    } else {
                        buffer.floatChannelData![c][i] = value
                    }
                }
            }
            produced += resampler.convert(buffer)
            t += Int(block)
        }
        let expected = Double(t) * 16_000 / rate
        XCTAssertEqual(Double(produced.count), expected, accuracy: expected * 0.03, "sample count", file: file, line: line)
        let steady = Array(produced.dropFirst(800))
        XCTAssertEqual(PCMCodec.rms(steady), 0.3536, accuracy: 0.02, "PCM must not be dropped or zeroed", file: file, line: line)
    }

    func testAirPodsHFPWideband24kMono() {
        runSine(format: AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!)
    }

    func testAirPodsHFPNarrowband16kMonoPassThrough() {
        runSine(format: AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!)
    }

    func testWebcam48kStereo() {
        runSine(format: AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!)
    }

    func testBuiltIn44k1Mono() {
        runSine(format: AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false)!)
    }

    func testVoiceProcessingStyleThreeChannelUsesChannelZero() {
        // Multichannel formats only exist with a layout (as CoreAudio provides for VP aggregates / USB mic arrays).
        let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 3)!
        runSine(format: AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: false, channelLayout: layout))
    }

    func testInterleavedInt16Input() {
        runSine(format: AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: true)!)
    }

    func testResampledOutputChunksTo512() {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
        let resampler = MicResampler(inputFormat: format)!
        var chunker = MicChunker()
        var chunks = 0
        for _ in 0..<40 {
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 768)!
            buffer.frameLength = 768
            for i in 0..<768 { buffer.floatChannelData![0][i] = 0.1 }
            chunks += chunker.append(resampler.convert(buffer)).count
        }
        XCTAssertGreaterThanOrEqual(chunks, 38) // 40 × 512 samples in, minus converter priming
    }
}

final class MeterLevelTests: XCTestCase {
    func testDecibelMapping() {
        XCTAssertEqual(PCMCodec.meterLevel(rms: 0), 0)
        XCTAssertEqual(PCMCodec.meterLevel(rms: .nan), 0)
        XCTAssertEqual(PCMCodec.meterLevel(rms: 0.001), 0, accuracy: 1e-4)      // -60 dBFS
        XCTAssertEqual(PCMCodec.meterLevel(rms: 0.3162), 1, accuracy: 1e-3)     // -10 dBFS
        XCTAssertEqual(PCMCodec.meterLevel(rms: 0.01), 0.4, accuracy: 1e-3)     // quiet AirPods speech ≈ -40 dBFS
        XCTAssertGreaterThan(PCMCodec.meterLevel(rms: 0.01), 0.01 * 4, "dB meter is far more visible than linear×4")
    }

    func testDigitalSilence() {
        XCTAssertTrue(PCMCodec.isDigitalSilence(rms: 0))
        XCTAssertFalse(PCMCodec.isDigitalSilence(rms: 0.0001))
    }
}

final class VoiceCaptionTrackerTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 1_000)
    private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }
    private let speech: Float = 0.05 // ≈ -26 dBFS
    private let noise: Float = 0.0005

    func testHiddenWhenIdleSession() {
        var tracker = VoiceCaptionTracker()
        tracker.observeTranscript(text: "hello", final: true, at: t0)
        XCTAssertEqual(tracker.caption(at: t0, state: .idle), .hidden)
    }

    func testLocalSpeechThenTranscribingThenHeardThenExpires() {
        var tracker = VoiceCaptionTracker()
        tracker.micStarted(at: t0)
        tracker.observeLocal(rms: noise, at: at(0.1))
        XCTAssertEqual(tracker.caption(at: at(0.1), state: .listening), .hidden)

        for i in 0..<15 { tracker.observeLocal(rms: speech, at: at(0.2 + Double(i) * 0.033)) }
        XCTAssertEqual(tracker.caption(at: at(0.7), state: .listening), .listening)

        tracker.observeLocal(rms: noise, at: at(1.5)) // past hangover → speech ended
        XCTAssertEqual(tracker.caption(at: at(1.5), state: .listening), .transcribing(""))

        tracker.observeTranscript(text: "open safari", final: false, at: at(1.6))
        XCTAssertEqual(tracker.caption(at: at(1.6), state: .listening), .transcribing("open safari"))

        tracker.observeTranscript(text: " Open Safari ", final: true, at: at(1.8))
        XCTAssertEqual(tracker.caption(at: at(2), state: .listening), .heard("Open Safari"))
        tracker.observeLocal(rms: noise, at: at(5.7))
        XCTAssertEqual(tracker.caption(at: at(5.7), state: .listening), .heard("Open Safari"))
        XCTAssertEqual(tracker.caption(at: at(5.9), state: .listening), .hidden, "heard holds ~4 s")
    }

    func testHeardPersistsWhileThinkingOrActing() {
        var tracker = VoiceCaptionTracker()
        tracker.observeTranscript(text: "send it", final: true, at: t0)
        XCTAssertEqual(tracker.caption(at: at(10), state: .acting), .working(status: "Working…", heard: "send it"))
        XCTAssertEqual(tracker.caption(at: at(12), state: .thinking), .working(status: "Thinking…", heard: "send it"))
        XCTAssertEqual(tracker.caption(at: at(12.1), state: .listening), .hidden)
    }

    func testShortBlipDoesNotTriggerTranscribing() {
        var tracker = VoiceCaptionTracker()
        tracker.observeLocal(rms: speech, at: t0)
        tracker.observeLocal(rms: noise, at: at(1))
        XCTAssertEqual(tracker.caption(at: at(1), state: .listening), .hidden)
    }

    func testDaemonVADOverridesLocalLevel() {
        var tracker = VoiceCaptionTracker()
        tracker.observeDaemon(isSpeaking: false, at: t0)
        tracker.observeLocal(rms: speech, at: t0) // loud TV, VAD says not speech
        XCTAssertEqual(tracker.caption(at: t0, state: .listening), .hidden)
        tracker.observeDaemon(isSpeaking: true, at: at(0.1))
        XCTAssertEqual(tracker.caption(at: at(0.1), state: .listening), .listening)
        // VAD stale → falls back to local level
        XCTAssertFalse(tracker.isSpeaking(at: at(3)))
    }

    func testTranscribingTimesOut() {
        var tracker = VoiceCaptionTracker()
        tracker.observeLocal(rms: speech, at: t0)
        tracker.observeLocal(rms: speech, at: at(0.5))
        tracker.observeLocal(rms: noise, at: at(1.2))
        XCTAssertEqual(tracker.caption(at: at(1.2), state: .listening), .transcribing(""))
        XCTAssertEqual(tracker.caption(at: at(7.5), state: .listening), .hidden)
    }

    func testMutedAndNoInputAndModelsAndMicFailure() {
        var tracker = VoiceCaptionTracker()
        tracker.micStarted(at: t0)
        XCTAssertEqual(tracker.caption(at: at(1), state: .listening), .hidden)
        XCTAssertEqual(tracker.caption(at: at(3.5), state: .listening), .noInput, "all-zero input for >3 s")
        tracker.observeLocal(rms: noise, at: at(3.6))
        XCTAssertEqual(tracker.caption(at: at(3.6), state: .listening), .hidden)

        tracker.models = ModelsStatusPayload(sttReady: false, ttsReady: true, vadReady: true, downloading: true, progress: 0.42, detail: nil)
        XCTAssertEqual(tracker.caption(at: at(3.7), state: .listening), .modelsNotReady("Voice models downloading · 42%"))

        tracker.muted = true
        XCTAssertEqual(tracker.caption(at: at(3.8), state: .listening), .muted)

        tracker.micFailed("Mic unavailable — x")
        XCTAssertEqual(tracker.caption(at: at(3.9), state: .listening), .micUnavailable("Mic unavailable — x"))
        tracker.micStarted(at: at(4))
        XCTAssertEqual(tracker.caption(at: at(4), state: .listening), .muted)
    }

    func testEmptyFinalClearsWithoutHeard() {
        var tracker = VoiceCaptionTracker()
        tracker.observeTranscript(text: "par", final: false, at: t0)
        tracker.observeTranscript(text: "", final: true, at: at(0.5))
        XCTAssertEqual(tracker.caption(at: at(0.6), state: .listening), .hidden)
    }
}

final class AudioLifecyclePolicyTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 5_000)
    private let airpods = AudioRoute(inputUID: "AP-UID:input", outputUID: "AP-UID:output", inputName: "ananya airpods 4",
                                     inputIsBluetooth: true, outputIsBluetooth: true)
    private let builtIn = AudioRoute(inputUID: "BuiltInMic", outputUID: "BuiltInSpeaker")
    private let webcam = AudioRoute(inputUID: "eMeet", outputUID: "BuiltInSpeaker")

    func testBluetoothNeverAttemptsVoiceProcessing() {
        let policy = AudioLifecyclePolicy()
        XCTAssertEqual(policy.aecDecision(requested: true, route: airpods), .skipBluetooth)
        // Built-in mic but AirPods as output: VP's aggregate still includes the BT device.
        let mixed = AudioRoute(inputUID: "BuiltInMic", outputUID: "AP", outputIsBluetooth: true)
        XCTAssertEqual(policy.aecDecision(requested: true, route: mixed), .skipBluetooth)
        XCTAssertEqual(policy.aecDecision(requested: true, route: builtIn), .attempt)
        XCTAssertEqual(policy.aecDecision(requested: false, route: builtIn), .notRequested)
    }

    func testBluetoothReasonNamesOutputWhenMicIsWired() {
        // Forensics A3: Yeti USB mic + AirPods output is not a "Bluetooth headset".
        let yetiAirPods = AudioRoute(inputUID: "Yeti", outputUID: "AP", outputIsBluetooth: true)
        XCTAssertEqual(AECDecision.skipBluetooth.userFacingReason(route: yetiAirPods),
                       "echo cancellation skipped: Bluetooth output")
        XCTAssertEqual(AECDecision.skipBluetooth.userFacingReason(route: airpods),
                       "echo cancellation is unavailable on Bluetooth headsets")
        XCTAssertNil(AECDecision.attempt.userFacingReason(route: yetiAirPods))
    }

    func testFailedDeviceIsNeverRetried() {
        var policy = AudioLifecyclePolicy()
        policy.recordAECFailure(route: webcam)
        XCTAssertEqual(policy.aecDecision(requested: true, route: webcam), .skipPreviouslyFailed)
        XCTAssertEqual(policy.aecDecision(requested: true, route: builtIn), .skipPreviouslyFailed, "shared output device failed too")
        XCTAssertEqual(policy.aecDecision(requested: true, route: AudioRoute(inputUID: "BuiltInMic", outputUID: "HDMI")), .attempt)
        policy.resetBreaker()
        XCTAssertEqual(policy.aecDecision(requested: true, route: webcam), .skipPreviouslyFailed, "memory survives explicit restarts")
    }

    func testTrailingNotificationDuringSettleIsIgnored() {
        var policy = AudioLifecyclePolicy()
        // The logged AirPods case: started, then a config change 120 ms later, engine still running, same devices.
        let decision = policy.evaluateConfigChange(firstNotificationAt: t0.addingTimeInterval(0.12), now: t0.addingTimeInterval(0.62),
                                                   startedAt: t0, engineRunning: true, routeAtStart: airpods, currentRoute: airpods)
        XCTAssertEqual(decision, .ignoreSettling)
        let later = policy.evaluateConfigChange(firstNotificationAt: t0.addingTimeInterval(10), now: t0.addingTimeInterval(10.5),
                                                startedAt: t0, engineRunning: true, routeAtStart: airpods, currentRoute: airpods)
        XCTAssertEqual(later, .ignoreUnchanged)
    }

    func testRealRouteChangeRestarts() {
        var policy = AudioLifecyclePolicy()
        XCTAssertEqual(policy.evaluateConfigChange(firstNotificationAt: t0, now: t0, startedAt: t0.addingTimeInterval(-0.2),
                                                   engineRunning: true, routeAtStart: builtIn, currentRoute: airpods), .restart)
        XCTAssertEqual(policy.evaluateConfigChange(firstNotificationAt: t0, now: t0, startedAt: t0.addingTimeInterval(-5),
                                                   engineRunning: false, routeAtStart: airpods, currentRoute: airpods), .restart,
                       "engine stopped itself (format change on the same device) still needs a rebuild")
    }

    func testCircuitBreakerMakesInfiniteLoopImpossible() {
        var policy = AudioLifecyclePolicy()
        var decisions: [ConfigChangeDecision] = []
        for i in 0..<6 { // the logged loop: a stopped engine every ~9 s
            let now = t0.addingTimeInterval(Double(i) * 9)
            decisions.append(policy.evaluateConfigChange(firstNotificationAt: now, now: now, startedAt: now.addingTimeInterval(-2),
                                                         engineRunning: false, routeAtStart: airpods, currentRoute: airpods))
        }
        XCTAssertEqual(decisions.prefix(3), [.restart, .restart, .restart])
        XCTAssertEqual(decisions.suffix(3), [.circuitOpen, .circuitOpen, .circuitOpen],
                       "latched: restarts aging out of the window must not re-arm a slow loop")
        XCTAssertTrue(policy.breakerOpen)
        policy.resetBreaker()
        let now = t0.addingTimeInterval(60)
        XCTAssertEqual(policy.evaluateConfigChange(firstNotificationAt: now, now: now, startedAt: nil, engineRunning: false,
                                                   routeAtStart: airpods, currentRoute: airpods), .restart)
    }
}
