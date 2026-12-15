// ABOUTME: Central coordinator: owns daemon supervision, IPC routing, perception, executor, takeover tap, audio and overlay.
// ABOUTME: Published UI state for the pill, drawer, menu bar, onboarding and settings. Kill/takeover paths never wait on the daemon.

import AppKit
import Combine
import OpenDiveCore
import SwiftUI
import os

struct TranscriptEntry: Identifiable, Equatable {
    let id: String
    var role: TranscriptRole
    var text: String
    var toolSummary: String?
    let time: Date
}

@MainActor
final class AppModel: ObservableObject {
    private let log = Logger(subsystem: "com.opendive.app", category: "app")

    // MARK: Published UI state

    @Published private(set) var sessionState: SessionState = .idle
    @Published private(set) var mode: SessionMode = .act
    @Published private(set) var speed: SpeedMode = .normal
    @Published private(set) var micMuted = false
    @Published var drawerOpen = false
    @Published private(set) var transcript: [TranscriptEntry] = []
    @Published private(set) var telemetry = TelemetrySnapshot()
    @Published private(set) var level: Float = 0
    @Published private(set) var liveUserTranscript = ""
    @Published private(set) var daemonStatus = "Starting"
    @Published private(set) var connection: DaemonClient.ConnectionState = .disconnected
    @Published private(set) var modelsStatus: ModelsStatusPayload?
    @Published private(set) var displays: [DisplayInfo] = []
    @Published private(set) var selectedDisplayID: CGDirectDisplayID?
    @Published private(set) var notice: String?
    /// Live voice caption chip above the pill (Listening… / Transcribing… / Heard "…" / mic status).
    @Published private(set) var voiceCaption: VoiceCaption = .hidden
    /// Local mic meter 0..1 — shown even when the daemon reports silence, so the user sees the mic hears them.
    @Published private(set) var localMicLevel: Float = 0
    /// OpenDive's own TTS is audible right now.
    @Published private(set) var assistantSpeaking = false
    /// Label of the action being executed ("Opening Calendar…"), nil when not acting.
    @Published private(set) var currentActivity: String?

    /// THINKING/ACTING: the pill spins so the user always knows OpenDive is working on their command.
    var isWorking: Bool { sessionState == .thinking || sessionState == .acting }

    var pillStatusLabel: String {
        if sessionState == .listening, assistantSpeaking { return "Speaking" }
        return sessionState.label
    }

    let settings: SettingsStore
    let overlayModel = OverlayModel()

    // MARK: Engines

    private let supervisor = DaemonSupervisor()
    private let client = DaemonClient()
    private let capture = ScreenCaptureEngine()
    private let ax = AXSnapshotter()
    private let executor = ActionExecutor()
    private let tap = HumanOverrideTap()
    private let audio = AudioEngine()
    private lazy var overlay = OverlayController(model: overlayModel)
    private let takeoverChip = TakeoverChipController()

    private var pendingStart = false
    private var lastDiffDispatch = Date.distantPast
    private var diffDispatchWork: DispatchWorkItem?
    private var tapRetryTimer: Timer?
    private var noticeWork: DispatchWorkItem?
    private var cancellables = Set<AnyCancellable>()

    private var captionTracker = VoiceCaptionTracker()
    private var captionTimer: Timer?
    private var daemonLevel: Float = 0
    private var daemonLevelAt = Date.distantPast
    private var aecFallbackNoticeShown = false
    /// The user picked a display in the picker: never auto-follow the frontmost window away from it.
    private var displayPinnedByUser = false
    /// Region + mapper of the most recently sent frame. Actions and overlay annotations refer to *that* frame's
    /// 0..1000 space, so they must be mapped with it (on ultrawides it is a viewport, not the whole display).
    private var frameGeometry: (displayID: CGDirectDisplayID, mapper: CoordinateMapper, pixelSize: CGSize)?
    /// Candidate display for follow-the-frontmost-window, and since when it has been stable.
    private var followCandidate: (id: CGDirectDisplayID, since: Date)?
    /// In-flight capture (re)start. Frames wait for it so a frame from the old display is never labelled with the new id.
    private var perceptionTask: Task<Void, Never>?
    private var captureRestartedAt = Date.distantPast

    var selectedDisplay: DisplayInfo? {
        displays.first { $0.id == selectedDisplayID } ?? displays.first
    }

    init(settings: SettingsStore) {
        self.settings = settings
        refreshDisplays()
        wireSupervisor()
        wireClient()
        wireTap()
        wireAudio()
        wireCapture()
        wireHUD()
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.refreshDisplays() }
            .store(in: &cancellables)
    }

    // MARK: App lifecycle

    func launch() {
        overlay.rebuild()
        supervisor.apiKeyProvider = { KeychainStore.loadAPIKey() }
        supervisor.daemonDirectoryOverride = { [weak self] in self?.settings.daemonDirectory ?? "" }
        supervisor.start()
        installTapIfPossible()
    }

    func shutdown() {
        if sessionState.isActive { stopSession(reason: "app_quit") }
        tap.uninstall()
        client.disconnect()
        supervisor.stop()
    }

    func restartDaemon() {
        client.disconnect()
        supervisor.stop()
        supervisor.start()
    }

    // MARK: Session control

    /// Hotkey / menu / dock: start if idle, end if active (SPEC §7.1).
    func toggleSession() {
        sessionState.isActive ? stopSession(reason: "user_hotkey") : startSession()
    }

    func startSession() {
        guard !sessionState.isActive else { return }
        refreshDisplays()
        if !displayPinnedByUser, let front = DisplayCatalog.frontmostWindow(),
           let id = DisplayCatalog.displayID(containing: front.bounds, in: displays) {
            // Capture where the user is working (live test: 4 displays; Calendar on the ultrawide).
            selectedDisplayID = id
        }
        guard let display = selectedDisplay else {
            flash("No display available")
            return
        }
        frameGeometry = nil
        log.notice("""
            session start: capture display id=\(display.id, privacy: .public) "\(display.name, privacy: .public)" \
            bounds=\(Self.describe(display.quartzBounds), privacy: .public) of \(self.displays.count, privacy: .public) displays \
            pinned=\(self.displayPinnedByUser, privacy: .public)
            """)
        Flight.rec("session", "start", ["display_id": .of(display.id), "display_name": .string(display.name),
                                        "display_bounds": Flight.rect(display.quartzBounds), "pinned": .bool(displayPinnedByUser),
                                        "mode": .string(mode.rawValue), "speed": .string(speed.rawValue),
                                        "daemon_connected": .bool(client.isConnected)])
        applyLocalState(.listening)
        overlayModel.setDisplay(display)
        overlay.rebuild()

        restartPerception(on: display)
        startAudio()

        if client.isConnected {
            sendSessionStart(display: display)
        } else {
            pendingStart = true
            flash("Connecting to local daemon…")
            if case .failed = supervisor.phase { supervisor.start() }
            if supervisor.phase == .stopped { supervisor.start() }
        }
    }

    private func sendSessionStart(display: DisplayInfo) {
        pendingStart = false
        client.send(MessageType.sessionConfigUpdate, settings.configPayload(apiKey: KeychainStore.loadAPIKey()))
        client.send(MessageType.sessionStart, SessionStartPayload(mode: mode, speed: speed, display: display.descriptor,
                                                                  pttEnabled: settings.pttEnabled))
    }

    func stopSession(reason: String, notifyDaemon: Bool = true) {
        // .notice: every session end is attributable in the unified log (live test saw an unexplained "audio stopped").
        log.notice("session stop requested: reason=\(reason, privacy: .public) from state=\(self.sessionState.rawValue, privacy: .public)")
        Flight.rec("session", "stop", ["reason": .string(reason), "from_state": .string(sessionState.rawValue),
                                       "notify_daemon": .bool(notifyDaemon)])
        executor.abortCurrentBatch()
        audio.stopPlayback()
        if notifyDaemon { client.send(MessageType.sessionStop, SessionReasonPayload(reason: reason)) }
        pendingStart = false
        if sessionState.isActive {
            applyLocalState(.idle) // tears down audio, capture, overlay and HUDs
        } else {
            teardownLocalSession()
        }
    }

    private func teardownLocalSession() {
        audio.stop()
        let pendingStart = perceptionTask
        pendingStart?.cancel()
        perceptionTask = nil
        // Stop after any in-flight start finishes, so a late start can never leave the stream running.
        Task { await pendingStart?.value; await capture.stop() }
        overlayModel.resetAll()
        takeoverChip.hide()
        tap.setOwnUIRects([])
        diffDispatchWork?.cancel()
        liveUserTranscript = ""
        level = 0
        localMicLevel = 0
        daemonLevel = 0
        captionTracker.reset()
        captionTracker.muted = micMuted
        captionTracker.models = modelsStatus
        captionTimer?.invalidate()
        captionTimer = nil
        aecFallbackNoticeShown = false
        voiceCaption = .hidden
        assistantSpeaking = false
        currentActivity = nil
        frameGeometry = nil
        followCandidate = nil
    }

    /// Pill pause button: pause when running, resume when paused.
    func togglePause() {
        if sessionState == .pausedUserTakeover {
            resume()
        } else if sessionState.isActive {
            executor.abortCurrentBatch()
            audio.stopPlayback()
            client.send(MessageType.sessionPause, SessionReasonPayload(reason: "user_pause"))
            applyLocalState(.pausedUserTakeover)
        }
    }

    func resume(reason: String = "user_resume") {
        guard sessionState == .pausedUserTakeover else { return }
        log.notice("resuming session: reason=\(reason, privacy: .public)")
        Flight.rec("session", "resume", ["reason": .string(reason)])
        client.send(MessageType.sessionResume, SessionReasonPayload(reason: reason))
        applyLocalState(.listening)
    }

    func stopButton() {
        if let aborted = executor.abortCurrentBatch() {
            client.send(MessageType.userOverride, UserOverridePayload(kind: .stopButton, abortedBatchId: aborted.batchId,
                                                                      lastCompletedIndex: aborted.lastCompletedIndex))
        }
        stopSession(reason: "stop_button")
    }

    func setMode(_ newMode: SessionMode) {
        guard newMode != mode else { return }
        mode = newMode
        overlayModel.mode = newMode
        if newMode == .guide {
            // Guide lock is immediate: abort anything in flight before the daemon even hears about it.
            executor.abortCurrentBatch()
            overlayModel.hideCursor()
        }
        updateTapArming()
        client.send(MessageType.sessionConfigUpdate, SessionConfigUpdatePayload(mode: newMode))
        flash(newMode == .guide ? "Guide mode — input execution locked" : "Act mode — full cursor and keyboard control")
    }

    func setSpeed(_ newSpeed: SpeedMode) {
        guard newSpeed != speed else { return }
        speed = newSpeed
        overlayModel.fastest = newSpeed == .fastest
        client.send(MessageType.sessionConfigUpdate, SessionConfigUpdatePayload(speed: newSpeed))
    }

    func toggleMute() {
        micMuted.toggle()
        audio.setMuted(micMuted)
        captionTracker.muted = micMuted
        // Unmuting retries audio if it stopped (e.g. the restart circuit breaker opened on an unstable route).
        if !micMuted, sessionState.isActive, !audio.isRunning { startAudio() }
        refreshCaption()
        client.send(MessageType.sessionConfigUpdate, SessionConfigUpdatePayload(micMuted: micMuted))
    }

    func sendText(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if !sessionState.isActive { startSession() }
        // A typed command while paused is an implicit Resume (mirrors voice auto-resume).
        if sessionState == .pausedUserTakeover { resume(reason: "text_command") }
        client.send(MessageType.userTextInput, UserTextInputPayload(text: text))
    }

    func selectDisplay(_ id: CGDirectDisplayID, byUser: Bool = true) {
        guard let display = displays.first(where: { $0.id == id }) else { return }
        if byUser { displayPinnedByUser = true }
        log.notice("capture display → id=\(id, privacy: .public) bounds=\(Self.describe(display.quartzBounds), privacy: .public) byUser=\(byUser, privacy: .public)")
        Flight.rec("display", "select", ["display_id": .of(id), "name": .string(display.name), "bounds": Flight.rect(display.quartzBounds),
                                         "by_user": .bool(byUser), "pinned": .bool(displayPinnedByUser),
                                         "previous_display_id": .of(selectedDisplayID), "session_active": .bool(sessionState.isActive)])
        selectedDisplayID = id
        frameGeometry = nil
        overlayModel.setDisplay(display)
        if sessionState.isActive {
            // Display-only update first, so the daemon's cfg.display already matches the next frame's display_id.
            client.send(MessageType.sessionConfigUpdate, SessionConfigUpdatePayload(display: display.descriptor))
            restartPerception(on: display)
        }
    }

    private func restartPerception(on display: DisplayInfo) {
        captureRestartedAt = Date()
        let previous = perceptionTask
        perceptionTask = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled, self.sessionState.isActive else { return }
            await self.startPerception(on: display)
        }
    }

    func pushSettingsToDaemon(includeAPIKey: Bool = false) {
        let key = includeAPIKey ? (KeychainStore.loadAPIKey() ?? "") : nil
        client.send(MessageType.sessionConfigUpdate, settings.configPayload(apiKey: key))
        audio.setPushToTalk(enabled: settings.pttEnabled)
    }

    func requestModelsStatus() {
        client.send(MessageType.modelsStatusRequest, EmptyPayload())
    }

    func requestModelsDownload() {
        client.send(MessageType.modelsDownloadRequest, EmptyPayload())
    }

    func refreshDisplays() {
        displays = DisplayCatalog.all()
        Flight.rec("display", "catalog", ["displays": .array(displays.map { d in
            ["id": .of(d.id), "name": .string(d.name), "quartz_bounds": Flight.rect(d.quartzBounds), "scale": .of(d.scale),
             "main": .bool(d.id == CGMainDisplayID())]
        }), "selected_display_id": .of(selectedDisplayID)])
        if selectedDisplayID == nil || !displays.contains(where: { $0.id == selectedDisplayID }) {
            selectedDisplayID = DisplayCatalog.defaultDisplay()?.id
        }
        if let display = selectedDisplay { overlayModel.setDisplay(display) }
    }

    // MARK: Local state

    private func applyLocalState(_ state: SessionState) {
        let previous = sessionState
        if previous != state {
            log.notice("state \(previous.rawValue, privacy: .public) → \(state.rawValue, privacy: .public)")
            Flight.rec("state", "transition", ["from": .string(previous.rawValue), "to": .string(state.rawValue)])
        }
        sessionState = state
        if state != .acting { currentActivity = nil }
        captionTracker.activity = currentActivity
        overlayModel.sessionState = state
        overlay.refreshVisibility()
        updateTapArming()

        if state == .pausedUserTakeover {
            overlayModel.hideCursor()
            takeoverChip.show(on: selectedDisplay)
        } else {
            takeoverChip.hide()
        }
        updateOwnUIRects()
        if state == .idle, previous.isActive { teardownLocalSession() }
        refreshCaption()
    }

    private func updateTapArming() {
        tap.setArming(mouseTakeover: sessionState.armsMouseTakeover && mode == .act, kill: sessionState.isActive)
    }

    private func flash(_ message: String) {
        notice = message
        noticeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.notice = nil }
        noticeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6, execute: work)
    }

    // MARK: Wiring: daemon + IPC

    private func wireSupervisor() {
        supervisor.onPhaseChange = { [weak self] phase in
            guard let self else { return }
            switch phase {
            case .stopped: self.daemonStatus = "Stopped"
            case .launching: self.daemonStatus = "Starting"
            case .failed(let reason):
                self.daemonStatus = reason
                self.log.error("daemon failed: \(reason, privacy: .public)")
                Flight.rec("daemon", "failed", ["reason": .string(reason)])
            case .ready(let info):
                self.daemonStatus = "Ready"
                self.client.connect(info: info, token: self.supervisor.token)
            }
        }
    }

    private func wireClient() {
        client.onConnectionChange = { [weak self] state in
            guard let self else { return }
            self.connection = state
            if state == .connected {
                self.daemonStatus = "Connected"
                self.pushSettingsToDaemon(includeAPIKey: true)
                self.client.send(MessageType.modelsStatusRequest, EmptyPayload())
                if (self.pendingStart || self.sessionState.isActive), let display = self.selectedDisplay {
                    self.sendSessionStart(display: display)
                }
            }
        }
        client.onHeartbeatLost = { [weak self] in
            self?.daemonStatus = "Daemon unresponsive — restarting"
            self?.supervisor.restart()
        }
        // Latency-critical messages are handled on the IPC queue; everything else hops to main.
        client.onText = { [weak self] text in
            guard let self, let header = try? EnvelopeCodec.header(of: text) else { return }
            switch header.type {
            case MessageType.audioStopPlayback:
                self.audio.stopPlayback()
            case MessageType.actionCancelBatch:
                let batch = try? EnvelopeCodec.payload(CancelBatchPayload.self, from: text)
                self.executor.abortCurrentBatch(matching: batch?.batchId)
            default:
                break
            }
            Task { @MainActor in self.route(type: header.type, text: text) }
        }
        client.onBinary = { [weak self] frame in
            guard frame.channel == .ttsPCM else { return }
            self?.audio.enqueueTTS(frame.body)
        }
    }

    private func route(type: String, text: String) {
        do {
            switch type {
            case MessageType.stateChanged:
                let p = try EnvelopeCodec.payload(StateChangedPayload.self, from: text)
                applyLocalState(p.state) // IDLE triggers local teardown inside applyLocalState

            case MessageType.perceptionRequestFrame:
                let p = try EnvelopeCodec.payload(RequestFramePayload.self, from: text)
                let trigger: FrameTrigger = p.reason == "post_action" ? .postAction : .onDemand
                dispatchFrame(trigger: trigger, maxEdge: p.maxEdge, quality: p.quality)

            case MessageType.audioLevel:
                let p = try EnvelopeCodec.payload(AudioLevelPayload.self, from: text)
                daemonLevel = Float(min(max(p.rms, 0), 1))
                daemonLevelAt = Date()
                captionTracker.observeDaemon(isSpeaking: p.isSpeaking, at: daemonLevelAt)
                updateDisplayedLevel()
                autoResumeOnSpeechIfPaused()

            case MessageType.audioSTTTranscript:
                let p = try EnvelopeCodec.payload(STTTranscriptPayload.self, from: text)
                liveUserTranscript = p.final == true ? "" : p.text
                captionTracker.observeTranscript(text: p.text, final: p.final == true, at: Date())
                refreshCaption()

            case MessageType.transcriptAppend, MessageType.transcriptDelta:
                let p = try EnvelopeCodec.payload(TranscriptPayload.self, from: text)
                applyTranscript(p, isDelta: type == MessageType.transcriptDelta)

            case MessageType.actionExecute:
                let p: ActionExecutePayload
                do {
                    p = try EnvelopeCodec.payload(ActionExecutePayload.self, from: text)
                } catch {
                    // Never leave the daemon waiting 60 s on a payload we cannot read: answer with an error result.
                    log.error("action.execute decode failed: \(String(describing: error), privacy: .public) raw=\(text.prefix(600), privacy: .public)")
                    Flight.rec("action", "decode_failed", ["error": .string(String(describing: error)), "raw": .string(String(text.prefix(8000)))])
                    if let fallback = ActionLogFormatter.undecodableResult(rawEnvelope: text, error: error) {
                        client.send(MessageType.actionResult, fallback)
                    }
                    return
                }
                execute(p)

            case MessageType.overlayCommand:
                overlayModel.apply(try EnvelopeCodec.payload(OverlayCommandPayload.self, from: text))

            case MessageType.safetyPrompt:
                // Safety gates were removed by product decision (Act runs autonomously; takeover + Esc×2 are the
                // brakes). A daemon that still sends a prompt is answered immediately so it never blocks waiting.
                let p = try EnvelopeCodec.payload(SafetyPromptPayload.self, from: text)
                let decision: ConfirmationDecision = p.riskLevel == .high ? .approve : .executeNow
                log.notice("auto-answering safety.prompt \(p.requestId, privacy: .public) with \(decision.rawValue, privacy: .public)")
                Flight.rec("safety", "auto_answer", ["request_id": .string(p.requestId), "decision": .string(decision.rawValue)])
                client.send(MessageType.userConfirmationResponse, ConfirmationResponsePayload(requestId: p.requestId, decision: decision))

            case MessageType.modelsStatus:
                modelsStatus = try EnvelopeCodec.payload(ModelsStatusPayload.self, from: text)
                captionTracker.models = modelsStatus
                refreshCaption()

            case MessageType.audioStopPlayback, MessageType.actionCancelBatch:
                break // handled on the IPC queue

            default:
                log.debug("unhandled message \(type, privacy: .public)")
                Flight.rec("ipc", "unhandled", ["type": .string(type)])
            }
        } catch {
            log.error("decode \(type, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            Flight.rec("ipc", "decode_failed", ["type": .string(type), "error": .string(String(describing: error)),
                                                "raw": .string(String(text.prefix(8000)))])
        }
    }

    private func applyTranscript(_ p: TranscriptPayload, isDelta: Bool) {
        if let telemetryUpdate = p.telemetry { telemetry.merge(telemetryUpdate) }
        if let index = transcript.firstIndex(where: { $0.id == p.entryId }) {
            if let text = p.text { transcript[index].text = isDelta ? transcript[index].text + text : text }
            if let tool = p.toolSummary { transcript[index].toolSummary = tool }
        } else if p.text?.isEmpty == false || p.toolSummary != nil {
            transcript.append(TranscriptEntry(id: p.entryId, role: p.role, text: p.text ?? "", toolSummary: p.toolSummary, time: Date()))
            if transcript.count > 400 { transcript.removeFirst(transcript.count - 400) }
        }
    }

    // MARK: Takeover chip

    private func wireHUD() {
        takeoverChip.onResume = { [weak self] in self?.resume() }
        takeoverChip.onEnd = { [weak self] in self?.stopSession(reason: "user_end") }
    }

    /// Pushes the frames of OpenDive's own clickable windows (pill, drawer, chip) to the takeover tap, in Quartz
    /// global coordinates, so interacting with OpenDive never counts as a physical takeover of the desktop.
    private func updateOwnUIRects() {
        guard sessionState.isActive else {
            tap.setOwnUIRects([])
            return
        }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let rects = NSApp.windows
            .filter { $0.isVisible && !$0.ignoresMouseEvents }
            .map { window -> CGRect in
                let frame = window.frame
                return CGRect(x: frame.minX, y: primaryHeight - frame.maxY, width: frame.width, height: frame.height)
            }
        tap.setOwnUIRects(rects)
    }

    /// While paused, a sustained new utterance resumes immediately so the command runs without clicking Resume.
    /// Daemon VAD (`is_speaking`) is preferred; the local-level fallback needs ≥0.35 s so typing clacks don't resume.
    private func autoResumeOnSpeechIfPaused() {
        guard sessionState == .pausedUserTakeover, !micMuted else { return }
        if captionTracker.currentUtteranceDuration(at: Date()) >= 0.35 { resume(reason: "voice_command") }
    }

    // MARK: Execution

    private func execute(_ payload: ActionExecutePayload) {
        let currentMode = mode // Guide lock is evaluated on the Swift side, at receipt time.
        guard let display = selectedDisplay else {
            log.error("action.execute \(payload.batchId, privacy: .public): no display selected")
            client.send(MessageType.actionResult, ActionResultPayload(
                actionId: payload.actions.first?.actionId ?? payload.batchId, batchId: payload.batchId, status: .error,
                completedCount: 0, elapsedMs: 0, error: "no display available"))
            return
        }
        // Map with the geometry of the frame the model actually saw (viewport-aware), falling back to the display.
        let geometry = frameGeometry.flatMap { $0.displayID == display.id ? $0 : nil }
        let mapper = geometry?.mapper ?? display.mapper
        let front = DisplayCatalog.frontmostWindow()
        log.notice("""
            action.execute geometry: display_id=\(display.id, privacy: .public) \
            display_bounds=\(Self.describe(display.quartzBounds), privacy: .public) \
            capture_region=\(Self.describe(mapper.displayBounds), privacy: .public) \
            frame_size=\(geometry.map { "\(Int($0.pixelSize.width))x\(Int($0.pixelSize.height))" } ?? "none", privacy: .public) \
            frontmost=\(front?.owner ?? "-", privacy: .public) \
            frontmost_window=\(front.map { Self.describe($0.bounds) } ?? "-", privacy: .public)
            """)
        let tap = self.tap
        let ax = self.ax
        let capture = self.capture
        let overlayModel = self.overlayModel
        let hooks = ExecutorHooks(
            cursorMoved: { point in
                tap.noteSyntheticCursor(at: point)
                Task { @MainActor in overlayModel.cursorMoved(to: point) }
            },
            clicked: { point, button, clicks in
                Task { @MainActor in overlayModel.click(at: point, button: button, clicks: clicks) }
            },
            elementFrame: { id in ax.liveFrame(of: id) },
            uiChangeSince: { start in capture.changedFraction(since: start) },
            actionStarted: { [weak self] action in
                let label = WorkingStatus.label(for: action)
                Task { @MainActor in self?.showActivity(label) }
            }
        )
        let executor = self.executor
        let client = self.client
        let log = self.log
        log.notice("""
            action.execute batch=\(payload.batchId, privacy: .public) mode=\(currentMode.rawValue, privacy: .public) \
            n=\(payload.actions.count, privacy: .public): \(ActionLogFormatter.summary(payload), privacy: .public)
            """)
        Task.detached(priority: .userInitiated) {
            let result = await executor.execute(payload, mode: currentMode, mapper: mapper, hooks: hooks)
            if result.status == .ok, payload.actions.contains(where: { $0.tool == .focusApp }) {
                // The app may have come up on another monitor: move capture there *before* the result, so the
                // display-only config_update precedes the daemon's post_action frame request.
                await MainActor.run { [weak self] in _ = self?.followFrontmostDisplayNow(.afterFocusApp) }
            }
            log.notice("""
                action.result batch=\(result.batchId ?? "-", privacy: .public) status=\(result.status.rawValue, privacy: .public) \
                completed=\(result.completedCount, privacy: .public)/\(payload.actions.count, privacy: .public) \
                elapsed=\(result.elapsedMs, privacy: .public)ms error=\(result.error ?? "null", privacy: .public)
                """)
            client.send(MessageType.actionResult, result)
        }
    }

    private func showActivity(_ label: String) {
        guard sessionState == .acting else { return }
        currentActivity = label
        captionTracker.activity = label
        refreshCaption()
    }

    static func describe(_ r: CGRect) -> String {
        "(\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height)))"
    }

    // MARK: Takeover tap

    private func wireTap() {
        // These run on the tap thread: abort synchronously, notify the daemon, then update UI on main.
        tap.onTakeover = { [weak self] kind in
            guard let self else { return }
            let aborted = self.executor.abortCurrentBatch()
            self.client.send(MessageType.userOverride, UserOverridePayload(kind: kind, abortedBatchId: aborted?.batchId,
                                                                           lastCompletedIndex: aborted?.lastCompletedIndex))
            Task { @MainActor in self.applyLocalState(.pausedUserTakeover) }
        }
        tap.onEmergencyKill = { [weak self] in
            guard let self else { return }
            let aborted = self.executor.abortCurrentBatch()
            self.audio.stopPlayback()
            self.client.send(MessageType.userOverride, UserOverridePayload(kind: .escEsc, abortedBatchId: aborted?.batchId,
                                                                           lastCompletedIndex: aborted?.lastCompletedIndex))
            Task { @MainActor in self.stopSession(reason: "esc_esc") }
        }
        tap.onPushToTalk = { [weak self] down in
            guard let self else { return }
            Task { @MainActor in
                guard self.settings.pttEnabled, self.sessionState.isActive else { return }
                self.audio.setPushToTalkActive(down)
                self.client.send(MessageType.sessionConfigUpdate, SessionConfigUpdatePayload(pttActive: down))
            }
        }
    }

    func installTapIfPossible() {
        if tap.install() {
            tapRetryTimer?.invalidate()
            tapRetryTimer = nil
            updateTapArming()
            return
        }
        guard tapRetryTimer == nil else { return }
        tapRetryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, AXIsProcessTrusted() else { return }
                self.installTapIfPossible()
            }
        }
    }

    // MARK: Audio

    private func wireAudio() {
        let client = self.client
        audio.onMicChunk = { chunk, flags in
            client.sendBinary(channel: .micPCM, flags: flags, body: chunk)
        }
        // Previously the local level was dropped once connected, so a daemon reporting rms 0 (models still loading,
        // VAD gated, or a silent AirPods route) froze the waveform. Now both feed the pill: max(local, fresh daemon).
        audio.onLocalLevel = { [weak self] rms in
            Task { @MainActor in
                guard let self else { return }
                let now = Date()
                self.localMicLevel = self.micMuted ? 0 : PCMCodec.meterLevel(rms: rms)
                self.captionTracker.observeLocal(rms: rms, at: now)
                self.updateDisplayedLevel()
                self.autoResumeOnSpeechIfPaused()
            }
        }
        audio.onStatus = { [weak self] status in
            Task { @MainActor in self?.applyAudioStatus(status) }
        }
    }

    private func applyAudioStatus(_ status: AudioStatus) {
        switch status {
        case .running(let aec, let input, let aecUnavailableReason):
            captionTracker.micStarted(at: Date())
            log.notice("mic running on \(input, privacy: .public) (aec \(aec, privacy: .public))")
            Flight.rec("audio", "status", ["status": "running", "input": .string(input), "aec": .bool(aec),
                                           "aec_unavailable_reason": .of(aecUnavailableReason)])
            // Restarts on route changes report again; tell the user about the fallback once per session.
            if let aecUnavailableReason, !aecFallbackNoticeShown, sessionState.isActive {
                aecFallbackNoticeShown = true
                flash("Mic active on \(input) — \(aecUnavailableReason)")
            }
        case .stopped:
            captionTracker.micStopped()
        case .failed(let message):
            captionTracker.micFailed("Mic unavailable — \(message)")
        }
        refreshCaption()
    }

    private func updateDisplayedLevel() {
        let daemonFresh = Date().timeIntervalSince(daemonLevelAt) < 0.5 ? daemonLevel : 0
        level = max(localMicLevel, daemonFresh)
    }

    private func refreshCaption() {
        let caption = captionTracker.caption(at: Date(), state: sessionState)
        if caption != voiceCaption {
            voiceCaption = caption
            Flight.rec("ui", "caption", ["caption": .string(String(describing: caption)), "state": .string(sessionState.rawValue)])
        }
    }

    /// 5 Hz tick while a session is active so time-based caption transitions (hold, hangover, timeouts) fire.
    private func startCaptionTimer() {
        guard captionTimer == nil else { return }
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let speaking = self.audio.isPlayingTTS
                if speaking != self.assistantSpeaking { self.assistantSpeaking = speaking }
                self.captionTracker.assistantSpeaking = speaking
                self.refreshCaption()
                self.updateOwnUIRects() // the pill moves/resizes (drawer, caption, grip drag)
                self.followFrontmostDisplayIfIdle()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        captionTimer = timer
    }

    private func startAudio() {
        startCaptionTimer()
        captionTracker.muted = micMuted
        captionTracker.models = modelsStatus
        guard PermissionCenter.microphoneStatus() == .granted else {
            captionTracker.micFailed("Microphone not granted — type instead")
            refreshCaption()
            return
        }
        audio.setPushToTalk(enabled: settings.pttEnabled)
        audio.setMuted(micMuted)
        // Asynchronous: runs on the audio lifecycle queue (Bluetooth route negotiation can take seconds).
        // Success, AEC fallback and failure all arrive via `onStatus`.
        audio.start(aec: settings.aecEnabled)
    }

    // MARK: Perception

    /// Capture follows the display of the frontmost app's window (e.g. Calendar opened on another monitor).
    /// Only between turns (LISTENING, not speaking): the daemon treats a display change as a configuration change and
    /// interrupts the turn, so a mid-turn switch would abort the command (see handoff contract proposal #13).
    private func followFrontmostDisplayIfIdle() {
        let front = DisplayCatalog.frontmostWindow()
        let target = front.flatMap { DisplayCatalog.displayID(containing: $0.bounds, in: displays) }
        guard let front, let id = target,
              DisplayFollowPolicy.shouldFollow(trigger: .betweenTurns, state: sessionState, pinnedByUser: displayPinnedByUser,
                                               assistantSpeaking: assistantSpeaking, currentDisplay: selectedDisplayID,
                                               frontmostDisplay: id) else {
            followCandidate = nil
            return
        }
        let now = Date()
        guard let candidate = followCandidate, candidate.id == id else {
            followCandidate = (id, now)
            return
        }
        // Stable for 0.6 s: not a window being dragged across a monitor edge.
        guard now.timeIntervalSince(candidate.since) >= 0.6 else { return }
        followCandidate = nil
        log.notice("capture follows frontmost \(front.owner, privacy: .public) window \(Self.describe(front.bounds), privacy: .public) to display \(id, privacy: .public)")
        Flight.rec("display", "follow", ["trigger": "betweenTurns", "follow": true, "app": .string(front.owner),
                                         "window": Flight.rect(front.bounds), "to_display_id": .of(id)])
        selectDisplay(id, byUser: false)
    }

    /// Mid-turn follow (right after focus_app, or before a post_action frame): switch immediately, no debounce.
    /// Returns true if capture moved.
    @discardableResult
    private func followFrontmostDisplayNow(_ trigger: DisplayFollowTrigger) -> Bool {
        let front = DisplayCatalog.frontmostWindow()
        let target = front.flatMap { DisplayCatalog.displayID(containing: $0.bounds, in: displays) }
        let follow = target.map {
            DisplayFollowPolicy.shouldFollow(trigger: trigger, state: sessionState, pinnedByUser: displayPinnedByUser,
                                             assistantSpeaking: assistantSpeaking, currentDisplay: selectedDisplayID,
                                             frontmostDisplay: $0)
        } ?? false
        Flight.rec("display", "follow", [
            "trigger": .string(String(describing: trigger)), "follow": .bool(follow), "app": .of(front?.owner),
            "window": Flight.rect(front?.bounds), "frontmost_display_id": .of(target), "current_display_id": .of(selectedDisplayID),
            "pinned": .bool(displayPinnedByUser), "state": .string(sessionState.rawValue), "assistant_speaking": .bool(assistantSpeaking),
        ])
        guard follow, let front, let id = target else { return false }
        log.notice("capture follows frontmost \(front.owner, privacy: .public) window \(Self.describe(front.bounds), privacy: .public) to display \(id, privacy: .public) (\(String(describing: trigger), privacy: .public))")
        followCandidate = nil
        selectDisplay(id, byUser: false)
        return true
    }

    private func wireCapture() {
        capture.onVisualChange = { [weak self] _ in
            Task { @MainActor in self?.scheduleDiffDispatch() }
        }
    }

    private func startPerception(on display: DisplayInfo) async {
        guard PermissionCenter.screenRecordingGranted() else {
            flash("Screen Recording not granted")
            return
        }
        do {
            try await capture.start(displayID: display.id)
        } catch {
            log.error("capture start failed: \(error.localizedDescription, privacy: .public)")
            Flight.rec("capture", "start_failed", ["error": .string(error.localizedDescription)])
            flash("Screen capture failed: \(error.localizedDescription)")
        }
    }

    /// Adaptive keyframes (SPEC §3.2): once the screen settles after a change, send a `diff` frame (≥1 s apart).
    private func scheduleDiffDispatch() {
        guard sessionState == .listening || sessionState == .guiding else { return }
        diffDispatchWork?.cancel()
        let settle = ExecutionPacing.forSpeed(speed).settle
        let work = DispatchWorkItem { [weak self] in
            guard let self, Date().timeIntervalSince(self.lastDiffDispatch) >= 1.0,
                  Date().timeIntervalSince(self.capture.lastVisualChange) >= settle else { return }
            self.dispatchFrame(trigger: .diff, maxEdge: nil, quality: nil)
        }
        diffDispatchWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + settle, execute: work)
    }

    private func dispatchFrame(trigger: FrameTrigger, maxEdge: Int?, quality: Int?) {
        if trigger == .postAction { followFrontmostDisplayNow(.postActionFrame) }
        guard let display = selectedDisplay else { return }
        let pendingRestart = perceptionTask
        let restartedAt = captureRestartedAt
        // Ultrawide (e.g. 5120×1440 → 1440×405 at max_edge 1440) is unreadable: send a 16:9 viewport around the
        // frontmost window instead. Normal displays are captured whole.
        let front = DisplayCatalog.frontmostWindow()
        let previousRegion = frameGeometry.flatMap { $0.displayID == display.id ? $0.mapper.displayBounds : nil }
        let region = CaptureViewport.region(display: display.quartzBounds, anchor: front?.bounds, attached: front?.attached ?? [],
                                            previous: previousRegion)
        let mapper = CoordinateMapper(displayBounds: region, surfaceBounds: display.quartzBounds)
        let frameRequestId = UUID().uuidString.lowercased().prefix(8)
        Flight.rec("capture", "viewport", [
            "request": .string(String(frameRequestId)), "trigger": .string(trigger.rawValue), "display_id": .of(display.id),
            "display_bounds": Flight.rect(display.quartzBounds), "frontmost": .of(front?.owner), "frontmost_pid": .of(front?.pid),
            "main_window": Flight.rect(front?.bounds), "attached": .array((front?.attached ?? []).map { Flight.rect($0) }),
            "previous_region": Flight.rect(previousRegion), "region": Flight.rect(region), "changed": .bool(region != previousRegion),
            "max_edge": .of(maxEdge), "quality": .of(quality),
        ])
        if region != previousRegion {
            log.notice("""
                capture region display_id=\(display.id, privacy: .public) display_bounds=\(Self.describe(display.quartzBounds), privacy: .public) \
                region=\(Self.describe(region), privacy: .public) frontmost=\(front?.owner ?? "-", privacy: .public) \
                window=\(front.map { Self.describe($0.bounds) } ?? "-", privacy: .public) \
                attached=\(front.map { $0.attached.map(Self.describe).joined(separator: ",") } ?? "-", privacy: .public)
                """)
        }
        if trigger == .diff { lastDiffDispatch = Date() }
        let defaults: (edge: Int, quality: Int) = speed == .fastest ? (1024, 70) : (1440, 80)
        let edge = maxEdge ?? defaults.edge
        let q = quality ?? defaults.quality
        let blocklist = settings.sensitiveBlocklist
        let maskSecure = settings.maskSecureFields
        let settle = ExecutionPacing.forSpeed(speed).settle
        let capture = self.capture, ax = self.ax, client = self.client, log = self.log

        Task.detached(priority: .userInitiated) {
            // A display switch may be restarting the stream: wait so the frame really comes from `display`.
            await pendingRestart?.value
            guard capture.displayID == display.id else {
                log.error("capture not on display \(display.id, privacy: .public); dropping \(trigger.rawValue, privacy: .public) frame")
                Flight.rec("capture", "frame.dropped", ["request": .string(String(frameRequestId)), "reason": "capture_display_mismatch",
                                                        "capture_display_id": .of(capture.displayID), "display_id": .of(display.id)])
                return
            }
            let requestedAt = Date()
            let frame: CapturedFrame?
            if trigger == .postAction {
                let after = max(requestedAt.addingTimeInterval(-0.05), restartedAt)
                frame = await capture.frame(capturedAfter: after, timeout: settle + 0.25)
            } else {
                if let latest = capture.latestFrame {
                    frame = latest
                } else {
                    frame = await capture.frame(capturedAfter: .distantPast, timeout: 1.0)
                }
            }
            let captureMs = Date().timeIntervalSince(requestedAt) * 1000
            guard let frame else {
                log.error("no frame available for \(trigger.rawValue, privacy: .public)")
                Flight.rec("capture", "frame.dropped", ["request": .string(String(frameRequestId)), "reason": "no_frame",
                                                        "trigger": .string(trigger.rawValue), "waited_ms": .of(captureMs)])
                return
            }
            let composeStarted = Date()
            let snapshot = ax.snapshot(display: mapper, blocklist: blocklist)
            let windows = WindowInventory.onScreenWindows()
            guard let (encoded, regions) = FrameComposer.compose(
                pixelBuffer: frame.pixelBuffer, region: region, display: display.quartzBounds, maxEdge: edge, quality: q,
                planRegions: { size in
                    RedactionPlanner.plan(displayBounds: region, imageSize: size, windows: windows,
                                          secureFieldRects: snapshot.secureFieldRects, blocklist: blocklist,
                                          maskSecureFields: maskSecure)
                }) else {
                log.error("frame compose failed")
                Flight.rec("capture", "frame.dropped", ["request": .string(String(frameRequestId)), "reason": "compose_failed"])
                return
            }
            let meta = FrameMetaPayload(
                frameId: UUID().uuidString.lowercased(), mimeType: encoded.mimeType, displayId: display.id,
                width: Int(encoded.pixelSize.width), height: Int(encoded.pixelSize.height), trigger: trigger,
                frontmostApp: snapshot.frontmost, axElements: snapshot.elements,
                redactedRegions: regions.map(\.contractInfo))
            // Record the geometry before the frame leaves, so any action referring to it is mapped with it.
            await MainActor.run { [weak self] in
                guard let self, self.selectedDisplayID == display.id else { return }
                self.frameGeometry = (display.id, mapper, encoded.pixelSize)
                self.overlayModel.mapper = mapper
            }
            client.sendScreenFrame(imageBytes: encoded.data, meta: meta)
            let sourceSize = CGSize(width: CVPixelBufferGetWidth(frame.pixelBuffer), height: CVPixelBufferGetHeight(frame.pixelBuffer))
            Flight.rec("capture", "frame.sent", [
                "request": .string(String(frameRequestId)), "frame_id": .string(meta.frameId), "trigger": .string(trigger.rawValue),
                "display_id": .of(display.id), "region": Flight.rect(region), "source_pixels": Flight.size(sourceSize),
                "pixel_crop": Flight.rect(CaptureViewport.pixelCrop(region: region, display: display.quartzBounds, pixelSize: sourceSize)),
                "size": Flight.size(encoded.pixelSize), "mime": .string(encoded.mimeType), "bytes": .of(encoded.data.count),
                "quality": .of(q), "max_edge": .of(edge), "capture_ms": .of(captureMs),
                "compose_ms": .of(Date().timeIntervalSince(composeStarted) * 1000), "ax_elements": .of(snapshot.elements.count),
                "frontmost": .of(snapshot.frontmost?.name), "window_title": .of(snapshot.frontmost?.windowTitle),
                "redactions": .array(regions.map { ["reason": .string($0.reason), "pixel_rect": Flight.rect($0.pixelRect)] }),
            ])
            log.info("frame sent \(trigger.rawValue, privacy: .public) \(Int(encoded.pixelSize.width))x\(Int(encoded.pixelSize.height)) ax=\(snapshot.elements.count)")
        }
    }
}

#if DEBUG
extension AppModel {
    /// Preview-only state injection (see PreviewRenderer). Never called in normal runs.
    func applyPreviewState(state: SessionState, transcript: [TranscriptEntry], telemetry update: TelemetryPayload) {
        sessionState = state
        self.transcript = transcript
        telemetry.merge(update)
        drawerOpen = true
        level = 0.5
    }
}
#endif
