// ABOUTME: Single AVAudioEngine with VoiceProcessingIO hardware AEC (SPEC §6.1): mic → 16 kHz s16le chunks (0x01),
// ABOUTME: TTS 24 kHz f32le (0x02) → AVAudioPlayerNode. All graph lifecycle work runs on a serial queue, never the main thread.

import AVFoundation
import OpenDiveCore
import os

enum AudioStatus: Equatable {
    /// `aecUnavailableReason` is set when AEC was requested but not used (Bluetooth, earlier failure, VP error).
    case running(aec: Bool, input: String, aecUnavailableReason: String?)
    case stopped
    case failed(String)
}

final class AudioEngine: @unchecked Sendable {
    private let log = Logger(subsystem: "com.opendive.app", category: "audio")
    /// Owns engine/player creation, start, stop, config-change handling and watchdogs. Bluetooth HFP negotiation can
    /// block AVAudioEngine calls for seconds; keeping them here means the UI can never freeze on it.
    private let lifecycle = DispatchQueue(label: "com.opendive.audio.lifecycle", qos: .userInitiated)
    private let ttsFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: PCMCodec.ttsSampleRate, channels: 1, interleaved: false)!
    private let lock = NSLock()

    // Lifecycle-queue-only state.
    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?
    private var policy = AudioLifecyclePolicy()
    private var requestedAEC = true
    private var wanted = false
    private var startedAt: Date?
    private var routeAtStart: AudioRoute?
    private var pendingConfigChange: DispatchWorkItem?
    private var firstConfigNotificationAt: Date?

    // Lock-guarded state shared with the audio thread and other callers.
    private var player: AVAudioPlayerNode?
    private var chunker = MicChunker()
    private var running = false
    private var activeAEC = false
    private var muted = false
    private var pttEnabled = false
    private var pttActive = false
    /// Incremented on every graph start/stop so stale taps / watchdogs can tell they are outdated.
    private var generation = 0
    private var buffersSeen = 0
    private var audibleSeen = false
    private var chunksSent = 0
    /// Silences mic PCM while our own TTS is audible and there is no AEC (Bluetooth): stops the assistant
    /// hearing itself (echo loops, self barge-in aborting actions).
    private var echoGate = TTSEchoGate()
    private var echoGateLogged = false
    /// When the echo gate last closed (flight recorder: how long the mic was held for TTS).
    private var echoGateClosedAt: Date?
    /// Voice barge-in over the echo gate (no AEC): adaptive bleed threshold + sustain.
    private var bargeIn = BargeInDetector()
    private var bargeInEnabled = true
    /// Last ~0.5 s of real mic audio while gated: forwarded on barge-in so the utterance start is not lost.
    private var preRoll = PreRollRing(capacity: Int(PCMCodec.micSampleRate * 0.5))
    /// Spoken responses on/off: when off, TTS frames are dropped here too (defence against in-flight / legacy daemons).
    private var ttsEnabled = true
    /// Drops TTS chunks of a reply the user interrupted that were already in flight.
    private var interruptLatch = TTSInterruptLatch()
    /// Envelope of scheduled TTS chunks (start, end, rms) for the orb's voice animation. Fixed ring, no allocation.
    private var ttsEnvelope = [(start: TimeInterval, end: TimeInterval, rms: Float)](repeating: (0, 0, 0), count: 64)
    private var ttsEnvelopeIndex = 0
    private var ttsEnvelopeEnd: TimeInterval = 0

    /// Called on the audio thread with each 1024-byte (512-sample) chunk, plus flags (end-of-utterance on PTT release).
    var onMicChunk: ((Data, BinaryFrameFlags) -> Void)?
    /// Raw linear RMS of each converted tap block (~30 Hz, audio thread), measured *before* mute/PTT gating
    /// so the UI can show that the mic hears the user even when nothing is being streamed. Reports 0 while the TTS
    /// echo gate is closed (our own voice must not read as the user speaking).
    var onLocalLevel: ((Float) -> Void)?
    /// Engine lifecycle changes (lifecycle queue — hop to main for UI).
    var onStatus: ((AudioStatus) -> Void)?
    /// The user talked over OpenDive's speech (audio thread, after playback was already flushed locally).
    var onBargeIn: (() -> Void)?

    /// VoiceProcessingIO sometimes starts "successfully" but delivers only zeros.
    private static let vpSilenceWatchdog: TimeInterval = 2.5

    var isRunning: Bool { lock.withLock { running } }
    var isAECActive: Bool { lock.withLock { activeAEC } }

    // MARK: Lifecycle (public API is asynchronous and returns immediately)

    /// Explicit start (session start / mic enabled): closes the restart circuit breaker. Result arrives via `onStatus`.
    func start(aec: Bool) {
        lifecycle.async { [self] in
            wanted = true
            requestedAEC = aec
            policy.resetBreaker()
            guard engine == nil else { return }
            startPreferringAEC(retryDelays: [0.3, 1.0])
        }
    }

    func stop() {
        lifecycle.async { [self] in
            wanted = false
            pendingConfigChange?.cancel()
            pendingConfigChange = nil
            guard engine != nil else { return }
            teardownGraph()
            log.info("audio stopped")
            Flight.rec("audio", "stopped", ["mic_chunks_sent": .of(lock.withLock { chunksSent })])
            onStatus?(.stopped)
        }
    }

    /// Lifecycle queue. Chooses AEC per policy, falls back to standard I/O, and retries transient failures with backoff.
    private func startPreferringAEC(retryDelays: [TimeInterval]) {
        dispatchPrecondition(condition: .onQueue(lifecycle))
        guard wanted, engine == nil else { return }
        let route = AudioDevices.currentRoute()
        let decision = policy.aecDecision(requested: requestedAEC, route: route)
        var unavailableReason = decision.userFacingReason(route: route)
        if decision == .skipBluetooth || decision == .skipPreviouslyFailed {
            log.notice("skipping VoiceProcessingIO (\(String(describing: decision), privacy: .public)) on \(route.inputName ?? "default input", privacy: .public)")
            Flight.rec("audio", "aec.decision", ["decision": .string(String(describing: decision)), "input_name": .of(route.inputName),
                                                 "input_bluetooth": .bool(route.inputIsBluetooth),
                                                 "output_bluetooth": .bool(route.outputIsBluetooth)])
        }

        if decision.shouldAttempt {
            do {
                try startGraph(aec: true, route: route, aecUnavailableReason: nil)
                armSilenceWatchdog()
                return
            } catch {
                // -10875 etc.: remember the devices so this run never pays for another VP attempt on them.
                policy.recordAECFailure(route: route)
                unavailableReason = AECDecision.skipPreviouslyFailed.userFacingReason
                log.warning("VoiceProcessingIO start failed (\(error.localizedDescription, privacy: .public)); using standard audio, will not retry AEC on this device")
                Flight.rec("audio", "aec.start_failed", ["error": .string(error.localizedDescription), "input_name": .of(route.inputName)])
                teardownGraph()
            }
        }

        do {
            try startGraph(aec: false, route: AudioDevices.currentRoute(), aecUnavailableReason: unavailableReason)
        } catch {
            teardownGraph()
            log.error("audio start failed: \(error.localizedDescription, privacy: .public)")
            Flight.rec("audio", "start_failed", ["error": .string(error.localizedDescription)])
            if let delay = retryDelays.first {
                // A route mid-switch (A2DP → HFP) can briefly report a 0 Hz input.
                lifecycle.asyncAfter(deadline: .now() + delay) { [self] in
                    startPreferringAEC(retryDelays: Array(retryDelays.dropFirst()))
                }
            } else {
                onStatus?(.failed(error.localizedDescription))
            }
        }
    }

    private func startGraph(aec: Bool, route: AudioRoute, aecUnavailableReason: String?) throws {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        self.engine = engine

        let input = engine.inputNode
        if aec {
            try input.setVoiceProcessingEnabled(true)
            input.voiceProcessingOtherAudioDuckingConfiguration =
                AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
        }

        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: ttsFormat)

        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw NSError(domain: "OpenDive.Audio", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone input available"])
        }
        guard let resampler = MicResampler(inputFormat: inputFormat) else {
            throw NSError(domain: "OpenDive.Audio", code: 2, userInfo: [NSLocalizedDescriptionKey: "Cannot convert \(inputFormat) to 16 kHz mono"])
        }

        let token = lock.withLock { () -> Int in
            generation += 1
            buffersSeen = 0
            audibleSeen = false
            chunksSent = 0
            return generation
        }
        // ~32 ms of input per callback keeps latency low. The resampler is captured by the tap (not read from a
        // property) so teardown can never race the audio thread.
        let bufferSize = AVAudioFrameCount(max(256, inputFormat.sampleRate * 0.032))
        input.installTap(onBus: 0, bufferSize: bufferSize, format: inputFormat) { [weak self] buffer, _ in
            self?.process(buffer, resampler: resampler, generation: token)
        }

        engine.prepare()
        try engine.start()

        player.play()
        // Render → audible delay of this route (large on Bluetooth): the echo gate's tail covers it.
        let outputLatency = engine.outputNode.presentationLatency
        let isMuted = lock.withLock { () -> Bool in
            self.player = player
            running = true
            activeAEC = aec
            echoGate.flushed(at: Date())
            echoGate.aecActive = aec
            echoGate.outputLatency = outputLatency
            bargeIn.reset() // new route → new bleed level
            preRoll.clear()
            chunker.reset()
            return muted
        }
        if aec, input.isVoiceProcessingEnabled {
            input.isVoiceProcessingInputMuted = isMuted
        }
        startedAt = Date()
        routeAtStart = route
        installConfigObserver(for: engine)

        let device = route.inputName ?? "default input"
        // .notice so it persists in the unified log: `log show --info --predicate 'subsystem == "com.opendive.app"'`
        log.notice("""
            audio started aec=\(aec, privacy: .public) device=\(device, privacy: .public) \
            bluetooth=\(route.involvesBluetooth, privacy: .public) \
            tap=\(inputFormat.sampleRate, privacy: .public)Hz/\(inputFormat.channelCount, privacy: .public)ch \
            fmt=\(inputFormat.commonFormat.rawValue, privacy: .public) interleaved=\(inputFormat.isInterleaved, privacy: .public)
            """)
        Flight.rec("audio", "started", [
            "aec": .bool(aec), "aec_unavailable_reason": .of(aecUnavailableReason), "requested_aec": .bool(requestedAEC),
            "input_name": .of(route.inputName), "input_uid": .of(route.inputUID), "output_uid": .of(route.outputUID),
            "input_bluetooth": .bool(route.inputIsBluetooth), "output_bluetooth": .bool(route.outputIsBluetooth),
            "tap_sample_rate": .of(inputFormat.sampleRate), "tap_channels": .of(inputFormat.channelCount),
            "tap_format": .of(inputFormat.commonFormat.rawValue), "interleaved": .bool(inputFormat.isInterleaved),
            "tap_requested_frames": .of(Int(bufferSize)), "output_latency_ms": .of((outputLatency * 1000 * 10).rounded() / 10),
            "echo_tail_ms": .of(Int(lock.withLock { echoGate.effectiveTail } * 1000)),
        ])
        onStatus?(.running(aec: aec, input: device, aecUnavailableReason: aecUnavailableReason))
    }

    /// Lifecycle queue. Safe to call on a partially built graph.
    private func teardownGraph() {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        let player = lock.withLock { () -> AVAudioPlayerNode? in
            let current = self.player
            self.player = nil
            running = false
            activeAEC = false
            chunker.reset()
            generation += 1
            echoGate.flushed(at: Date())
            return current
        }
        player?.stop()
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            engine.reset()
        }
        engine = nil
        startedAt = nil
        routeAtStart = nil
    }

    // MARK: Configuration changes

    private func installConfigObserver(for engine: AVAudioEngine) {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        // Posted on an arbitrary CoreAudio thread; hop straight to the lifecycle queue.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            let receivedAt = Date()
            self?.lifecycle.async { self?.scheduleConfigChange(receivedAt: receivedAt) }
        }
    }

    /// Debounces bursts (Bluetooth route settling fires several) into one evaluation 500 ms after the last.
    private func scheduleConfigChange(receivedAt: Date) {
        if firstConfigNotificationAt == nil { firstConfigNotificationAt = receivedAt }
        pendingConfigChange?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.handleConfigChange() }
        pendingConfigChange = work
        lifecycle.asyncAfter(deadline: .now() + AudioLifecyclePolicy.debounce, execute: work)
    }

    private func handleConfigChange() {
        let firstAt = firstConfigNotificationAt ?? Date()
        firstConfigNotificationAt = nil
        pendingConfigChange = nil
        guard wanted, let engine else { return }

        let currentRoute = AudioDevices.currentRoute()
        let decision = policy.evaluateConfigChange(firstNotificationAt: firstAt, now: Date(), startedAt: startedAt,
                                                   engineRunning: engine.isRunning, routeAtStart: routeAtStart,
                                                   currentRoute: currentRoute)
        log.notice("""
            audio configuration change → \(String(describing: decision), privacy: .public) \
            (running=\(engine.isRunning, privacy: .public), input=\(currentRoute.inputName ?? "?", privacy: .public))
            """)
        Flight.rec("audio", "route.change", [
            "decision": .string(String(describing: decision)), "engine_running": .bool(engine.isRunning),
            "input_name": .of(currentRoute.inputName), "input_uid": .of(currentRoute.inputUID), "output_uid": .of(currentRoute.outputUID),
            "input_bluetooth": .bool(currentRoute.inputIsBluetooth), "output_bluetooth": .bool(currentRoute.outputIsBluetooth),
            "start_input_uid": .of(routeAtStart?.inputUID), "start_output_uid": .of(routeAtStart?.outputUID),
        ])
        switch decision {
        case .ignoreSettling, .ignoreUnchanged:
            return
        case .restart:
            teardownGraph()
            startPreferringAEC(retryDelays: [0.3, 1.0])
        case .circuitOpen:
            teardownGraph()
            log.error("audio route unstable — too many restarts; mic paused until the session or mic is restarted")
            Flight.rec("audio", "circuit_open", [:])
            onStatus?(.failed("audio route unstable — toggle the mic to retry"))
        }
    }

    /// If VP produced no buffers or only digital silence, restart once on standard I/O (unless the user muted).
    private func armSilenceWatchdog() {
        let token = lock.withLock { generation }
        lifecycle.asyncAfter(deadline: .now() + Self.vpSilenceWatchdog) { [self] in
            let (stale, silent, buffers) = lock.withLock {
                (generation != token || !running || !activeAEC || muted, !audibleSeen, buffersSeen)
            }
            guard !stale, silent, wanted, let route = routeAtStart else { return }
            log.warning("VoiceProcessingIO delivered \(buffers) buffers of digital silence; restarting on standard audio")
            Flight.rec("audio", "aec.silence_watchdog", ["buffers": .of(buffers)])
            policy.recordAECFailure(route: route)
            teardownGraph()
            startPreferringAEC(retryDelays: [0.3, 1.0])
        }
    }

    // MARK: Controls

    func setMuted(_ value: Bool) {
        lock.withLock { muted = value } // the tap gate applies immediately
        Flight.rec("audio", "mic.muted", ["muted": .bool(value)])
        lifecycle.async { [self] in
            guard let input = engine?.inputNode, input.isVoiceProcessingEnabled else { return }
            input.isVoiceProcessingInputMuted = value
        }
    }

    func setPushToTalk(enabled: Bool) {
        lock.withLock {
            pttEnabled = enabled
            if !enabled { pttActive = false }
        }
    }

    /// PTT press/release. On release the partial chunk is flushed with the end-of-utterance flag.
    func setPushToTalkActive(_ active: Bool) {
        let tail: Data? = lock.withLock {
            guard pttEnabled, active != pttActive else { return nil }
            pttActive = active
            return active ? nil : (chunker.flush() ?? PCMCodec.int16LEData(from: [Float](repeating: 0, count: PCMCodec.micChunkSamples)))
        }
        if let tail { onMicChunk?(tail, .endOfSegment) }
    }

    // MARK: Playback (any thread; never waits on the lifecycle queue)

    /// Schedules a 24 kHz float32 LE chunk from channel 0x02.
    func enqueueTTS(_ body: Data) {
        // One copy, wire bytes → the player's buffer (no intermediate [Float]); the buffer itself must be fresh because
        // the player owns it until .dataPlayedBack.
        let sampleCount = body.count / 4
        let uptime = ProcessInfo.processInfo.systemUptime
        guard sampleCount > 0, let player = lock.withLock({ () -> AVAudioPlayerNode? in
                  // Muted voice, or the tail of a reply the user just cut off: never (re)start speaking.
                  guard running, ttsEnabled, interruptLatch.admit(now: uptime) else { return nil }
                  return self.player
              }),
              let buffer = AVAudioPCMBuffer(pcmFormat: ttsFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
              let channel = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(PCMCodec.copyFloat32LE(body, into: channel, capacity: sampleCount))
        let duration = Double(buffer.frameLength) / ttsFormat.sampleRate
        let chunkRMS = PCMCodec.rms(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        let epoch = lock.withLock { () -> Int in
            let start = max(uptime, ttsEnvelopeEnd)
            ttsEnvelopeEnd = start + duration
            ttsEnvelope[ttsEnvelopeIndex] = (start, ttsEnvelopeEnd, chunkRMS)
            ttsEnvelopeIndex = (ttsEnvelopeIndex + 1) % ttsEnvelope.count
            return echoGate.scheduled(duration: duration, at: Date())
        }
        // .dataPlayedBack fires when the samples were actually rendered (or discarded by stop()), so the echo gate
        // tracks audible output rather than IPC arrival.
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { self.echoGate.playedBack(epoch: epoch, at: Date()) }
        }
        if !player.isPlaying { player.play() }
    }

    /// OpenDive's own TTS is currently audible (drives the "Speaking…" status).
    var isPlayingTTS: Bool { lock.withLock { echoGate.isPlaying(at: Date()) } }

    /// Approximate loudness (linear RMS) of the TTS audible right now, for the orb's voice-driven waves.
    var ttsLevel: Float {
        let now = ProcessInfo.processInfo.systemUptime
        return lock.withLock {
            guard echoGate.isPlaying(at: Date()) else { return 0 }
            for entry in ttsEnvelope where entry.start <= now && now < entry.end { return entry.rms }
            return 0
        }
    }

    /// Daemon-initiated flush (`audio.stop_playback`): `stop()` discards every scheduled buffer immediately (well under 25 ms).
    func stopPlayback(reason: String? = nil) {
        guard let player = lock.withLock({ self.player }) else { return }
        player.stop()
        lock.withLock {
            echoGate.flushed(at: Date())
            ttsEnvelopeEnd = 0
        }
        Flight.rec("audio", "tts.flushed", reason.map { ["reason": .string($0)] } ?? [:])
        if isRunning { player.play() }
    }

    /// User-initiated interrupt (orb click, Esc, TTS toggled off, voice barge-in): flush locally, open the mic without
    /// the echo tail, and drop chunks of this reply that are still in flight. Returns the local flush time in ms.
    @discardableResult
    func interruptPlayback(reason: AudioInterruptReason) -> Double {
        let started = DispatchTime.now().uptimeNanoseconds
        let player = lock.withLock { () -> AVAudioPlayerNode? in
            interruptLatch.interrupt(now: ProcessInfo.processInfo.systemUptime)
            return self.player
        }
        player?.stop()
        lock.withLock {
            echoGate.interrupted()
            ttsEnvelopeEnd = 0
        }
        if isRunning { player?.play() }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        Flight.rec("audio", "tts.interrupted", ["reason": .string(reason.rawValue), "flush_ms": .of((elapsedMs * 1000).rounded() / 1000)])
        return elapsedMs
    }

    /// Spoken responses on/off. Turning it off silences any current speech at once.
    func setTTSEnabled(_ enabled: Bool) {
        lock.withLock { ttsEnabled = enabled }
        if !enabled { interruptPlayback(reason: .ttsMuted) }
    }

    /// Voice barge-in while the echo gate holds the mic (no AEC). Click / Esc interrupts work regardless.
    func setVoiceBargeIn(enabled: Bool) {
        lock.withLock { bargeInEnabled = enabled }
    }

    // MARK: Capture

    private func process(_ buffer: AVAudioPCMBuffer, resampler: MicResampler, generation token: Int) {
        // Samples live in the resampler's reused storage; only the outgoing 1024-byte chunks are allocated.
        let converted = resampler.withConverted(buffer) { samples -> (Float, GateOutcome)? in
            guard !samples.isEmpty else { return nil }
            let rms = PCMCodec.rms(samples)
            return (rms, gateAndChunk(samples, rms: rms, generation: token))
        }
        guard let (rms, outcome) = converted ?? nil else { return }
        let chunks = outcome.chunks, firstChunk = outcome.firstChunk, echoGated = outcome.echoGated, echoEdge = outcome.echoEdge
        guard outcome.current else { return }
        if outcome.bargedIn {
            // Flush first (the user should hear silence immediately), then tell the coordinator → audio.interrupt.
            let flushMs = interruptPlayback(reason: .userBargeIn)
            log.notice("voice barge-in: user speech over TTS (rms=\(rms, privacy: .public), flush \(flushMs, privacy: .public) ms)")
            Flight.rec("audio", "barge_in", ["rms": .of(rms), "threshold": .of(outcome.bargeThreshold), "bleed": .of(outcome.bleed),
                                             "pre_roll_ms": .of(outcome.preRollMs)])
            onBargeIn?()
        }
        if let echoEdge {
            log.notice("mic echo gate \(echoEdge ? "closed (TTS audible, no AEC)" : "released", privacy: .public)")
            let now = Date()
            let closedFor: Double? = lock.withLock {
                defer { echoGateClosedAt = echoEdge ? now : nil }
                return echoEdge ? nil : echoGateClosedAt.map { now.timeIntervalSince($0) }
            }
            Flight.rec("audio", echoEdge ? "echo_gate.closed" : "echo_gate.released", ["held_s": .of(closedFor)])
        }
        // While echo-gated the meter shows silence too, so our own voice never reads as the user speaking.
        onLocalLevel?(echoGated ? 0 : rms)
        if firstChunk {
            log.notice("mic streaming: first 0x01 chunk sent (in=\(buffer.format.sampleRate, privacy: .public)Hz → 16 kHz, rms=\(rms, privacy: .public))")
            Flight.rec("audio", "mic.first_chunk", ["in_sample_rate": .of(buffer.format.sampleRate), "rms": .of(rms),
                                                    "tap_frames": .of(Int(buffer.frameLength)),
                                                    "tap_ms": .of((Double(buffer.frameLength) / buffer.format.sampleRate * 10_000).rounded() / 10)])
        }
        for chunk in chunks { onMicChunk?(chunk, []) }
    }

    private struct GateOutcome {
        var current = false
        var chunks: [Data] = []
        var firstChunk = false
        var echoGated = false
        var echoEdge: Bool?
        var bargedIn = false
        var bargeThreshold: Float = 0
        var bleed: Float = 0
        var preRollMs = 0
    }

    /// Audio thread, under `lock`: mute / PTT / echo gating, voice barge-in and 512-sample chunking.
    private func gateAndChunk(_ samples: UnsafeBufferPointer<Float>, rms: Float, generation token: Int) -> GateOutcome {
        lock.withLock {
            var out = GateOutcome()
            guard token == generation else { return out }
            out.current = true
            buffersSeen += 1
            if !PCMCodec.isDigitalSilence(rms: rms) { audibleSeen = true }
            let gated = muted || (pttEnabled && !pttActive)
            guard !gated else {
                chunker.reset()
                preRoll.clear()
                return out
            }
            // Holding push-to-talk is an explicit "I am talking": never echo-gate it.
            var echo = echoGate.isGating(at: Date()) && !pttActive
            if echo {
                preRoll.write(samples)
                if bargeInEnabled, bargeIn.observeGated(rms: rms, now: ProcessInfo.processInfo.systemUptime) {
                    // The user is talking over the assistant: open the mic now and forward what they already said.
                    out.bargedIn = true
                    out.bargeThreshold = bargeIn.threshold
                    out.bleed = bargeIn.bleedLevel
                    out.preRollMs = preRoll.count * 1000 / Int(PCMCodec.micSampleRate)
                    echo = false
                }
            }
            let edge: Bool? = echo != echoGateLogged ? echo : nil
            echoGateLogged = echo
            if edge == false { bargeIn.gateOpened() }
            // Zeros (not a gap) keep the 16 kHz cadence, so the daemon's endpointing still sees the utterance end.
            let chunks: [Data]
            if out.bargedIn {
                // Pre-roll already contains this block.
                chunks = preRoll.withOrderedRuns { a, b in chunker.append(a) + chunker.append(b) }
                preRoll.clear()
            } else if echo {
                chunks = chunker.appendSilence(count: samples.count)
            } else {
                preRoll.clear()
                chunks = chunker.append(samples)
            }
            out.firstChunk = chunksSent == 0 && !chunks.isEmpty
            chunksSent += chunks.count
            out.chunks = chunks
            out.echoGated = echo
            out.echoEdge = edge
            return out
        }
    }
}
