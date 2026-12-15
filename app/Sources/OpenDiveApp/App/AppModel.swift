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
    private lazy var reactive = ReactiveTargetEngine(capture: capture, executor: executor, ax: ax)
    /// A reflex run arms mouse takeover regardless of the daemon's state (§6.3: HumanOverrideTap always armed).
    private var reactiveArmed = false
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
        wireReactive()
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
                                                                  pttEnabled: settings.pttEnabled, capabilities: Capability.all))
    }

    func stopSession(reason: String, notifyDaemon: Bool = true) {
        // .notice: every session end is attributable in the unified log (live test saw an unexplained "audio stopped").
        log.notice("session stop requested: reason=\(reason, privacy: .public) from state=\(self.sessionState.rawValue, privacy: .public)")
        Flight.rec("session", "stop", ["reason": .string(reason), "from_state": .string(sessionState.rawValue),
                                       "notify_daemon": .bool(notifyDaemon)])
        executor.abortCurrentBatch()
        reactive.abort(reason == "esc_esc" ? .escEsc : .cancelled, error: "session_stop")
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
        if selectedDisplayID != id { reactive.abort(.windowChanged, error: "display switched") }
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
        tap.setArming(mouseTakeover: (sessionState.armsMouseTakeover || reactiveArmed) && mode == .act,
                      kill: sessionState.isActive || reactiveArmed)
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
            case MessageType.reactiveCancel:
                let cancel = try? EnvelopeCodec.payload(ReactiveCancelPayload.self, from: text)
                self.reactive.cancel(reactiveId: cancel?.reactiveId)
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
                let roi = NormalizedROI(p.roi).flatMap { $0.isFull ? nil : $0 }
                let trigger: FrameTrigger = roi != nil || p.reason == "roi" ? .roi : (p.reason == "post_action" ? .postAction : .onDemand)
                var request = FrameRequest(trigger: trigger, maxEdge: p.maxEdge, quality: p.quality)
                request.includeAx = p.includeAx ?? true
                request.observationId = p.requestId
                request.roi = roi
                request.basisFrameId = p.basisFrameId
                dispatchFrame(request)

            case MessageType.reactiveStart:
                startReactive(try EnvelopeCodec.payload(ReactiveStartPayload.self, from: text))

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

            case MessageType.audioStopPlayback, MessageType.actionCancelBatch, MessageType.reactiveCancel:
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
        Task.detached(priority: .high) {
            let result = await executor.execute(payload, mode: currentMode, mapper: mapper, hooks: hooks)
            let lastInputNs = executor.lastInputNs
            var displayMoved = false
            if result.status == .ok, payload.actions.contains(where: { $0.tool == .focusApp }) {
                // The app may have come up on another monitor: move capture there *before* the result, so the
                // display-only config_update precedes the daemon's post_action frame request.
                displayMoved = await MainActor.run { [weak self] in self?.followFrontmostDisplayNow(.afterFocusApp) ?? false }
            }
            log.notice("""
                action.result batch=\(result.batchId ?? "-", privacy: .public) status=\(result.status.rawValue, privacy: .public) \
                completed=\(result.completedCount, privacy: .public)/\(payload.actions.count, privacy: .public) \
                elapsed=\(result.elapsedMs, privacy: .public)ms error=\(result.error ?? "null", privacy: .public)
                """)
            // v1.1 post_action_push: the result goes out the moment the last input lands; the settled frame follows.
            let plan = PostActionPush.plan(status: result.status, captureAfter: payload.captureAfter)
            client.send(MessageType.actionResult, result) // plan[0] is always .sendResult
            guard plan.count > 1, let after = payload.captureAfter else { return }
            var request = FrameRequest(trigger: .postAction, maxEdge: after.maxEdge, quality: after.quality)
            request.includeAx = after.includeAx ?? true
            request.observationId = after.observationId
            request.batchId = payload.batchId
            if displayMoved {
                // Capture is restarting on another display: the settle evidence of the old stream does not apply.
                request.settle = (ms: 0, settled: false)
            } else {
                let settled = await capture.settledFrame(afterInputNs: lastInputNs, cap: after.settleCap)
                request.settle = (ms: settled.settleMs, settled: settled.settled)
                request.preferredFrame = settled.frame
            }
            let finalRequest = request
            await MainActor.run { [weak self] in self?.dispatchFrame(finalRequest) }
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
            self.reactive.abort(.userOverride)
            let aborted = self.executor.abortCurrentBatch()
            self.client.send(MessageType.userOverride, UserOverridePayload(kind: kind, abortedBatchId: aborted?.batchId,
                                                                           lastCompletedIndex: aborted?.lastCompletedIndex))
            Task { @MainActor in self.applyLocalState(.pausedUserTakeover) }
        }
        tap.onEmergencyKill = { [weak self] in
            guard let self else { return }
            self.reactive.abort(.escEsc)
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
            self.dispatchFrame(FrameRequest(trigger: .diff, maxEdge: nil, quality: nil))
        }
        diffDispatchWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + settle, execute: work)
    }

    /// One frame to send: daemon request (v1 / v1.1 `request_id`, `include_ax`, `roi`), diff, pushed post-action
    /// (`post_action_push`) or reactive verification.
    struct FrameRequest: @unchecked Sendable {
        var trigger: FrameTrigger
        var maxEdge: Int?
        var quality: Int?
        var includeAx = true
        var observationId: String?
        var roi: NormalizedROI?
        var basisFrameId: String?
        var batchId: String?
        var settle: (ms: Double, settled: Bool)?
        /// Frame already chosen by the settle tracker.
        var preferredFrame: CapturedFrame?

        init(trigger: FrameTrigger, maxEdge: Int?, quality: Int?) {
            self.trigger = trigger
            self.maxEdge = maxEdge
            self.quality = quality
        }
    }

    private func dispatchFrame(_ incoming: FrameRequest) {
        var request = incoming
        let trigger = request.trigger
        if trigger == .postAction, followFrontmostDisplayNow(.postActionFrame) { request.preferredFrame = nil }
        guard let display = selectedDisplay else { return }
        let pendingRestart = perceptionTask
        let restartedNs = MachClock.ns(for: captureRestartedAt)
        // Ultrawide (e.g. 5120×1440 → 1440×405 at max_edge 1440) is unreadable: send a 16:9 viewport around the
        // frontmost window instead. Normal displays are captured whole.
        let front = DisplayCatalog.frontmostWindow()
        let previousRegion = frameGeometry.flatMap { $0.displayID == display.id ? $0.mapper.displayBounds : nil }
        // ROI frames are cut from the viewport the daemon is looking at and never move it.
        let viewport = request.roi != nil && previousRegion != nil
            ? previousRegion!
            : CaptureViewport.region(display: display.quartzBounds, anchor: front?.bounds, attached: front?.attached ?? [],
                                     previous: previousRegion)
        let captureRegion = request.roi?.globalRect(in: viewport) ?? viewport
        let mapper = CoordinateMapper(displayBounds: viewport, surfaceBounds: display.quartzBounds)
        let imageMapper = CoordinateMapper(displayBounds: captureRegion, surfaceBounds: display.quartzBounds)
        let frameRequestId = request.observationId ?? String(UUID().uuidString.lowercased().prefix(8))
        Flight.rec("capture", "viewport", [
            "request": .string(frameRequestId), "trigger": .string(trigger.rawValue), "display_id": .of(display.id),
            "display_bounds": Flight.rect(display.quartzBounds), "frontmost": .of(front?.owner), "frontmost_pid": .of(front?.pid),
            "main_window": Flight.rect(front?.bounds), "attached": .array((front?.attached ?? []).map { Flight.rect($0) }),
            "previous_region": Flight.rect(previousRegion), "region": Flight.rect(viewport), "changed": .bool(viewport != previousRegion),
            "roi": request.roi.map { .array($0.array.map { .number(Double($0)) }) } ?? .null, "capture_region": Flight.rect(captureRegion),
            "max_edge": .of(request.maxEdge), "quality": .of(request.quality), "include_ax": .bool(request.includeAx),
            "batch_id": .of(request.batchId), "settle_ms": .of(request.settle?.ms), "settled": .of(request.settle?.settled),
        ])
        if viewport != previousRegion {
            log.notice("""
                capture region display_id=\(display.id, privacy: .public) display_bounds=\(Self.describe(display.quartzBounds), privacy: .public) \
                region=\(Self.describe(viewport), privacy: .public) frontmost=\(front?.owner ?? "-", privacy: .public) \
                window=\(front.map { Self.describe($0.bounds) } ?? "-", privacy: .public) \
                attached=\(front.map { $0.attached.map(Self.describe).joined(separator: ",") } ?? "-", privacy: .public)
                """)
        }
        if trigger == .diff { lastDiffDispatch = Date() }
        let defaults: (edge: Int, quality: Int) = speed == .fastest ? (1024, 65) : (1280, 70)
        let edge = request.maxEdge ?? defaults.edge
        let q = request.quality ?? defaults.quality
        let blocklist = settings.sensitiveBlocklist
        let maskSecure = settings.maskSecureFields
        let legacySettle = ExecutionPacing.forSpeed(speed).settle + 0.25
        let lastInputNs = executor.lastInputNs
        // sourceRect follows the viewport only where it is smaller than the display (ultrawide).
        let coverageTarget: CGRect? = viewport.size == display.quartzBounds.size ? nil : viewport
        let capture = self.capture, ax = self.ax, client = self.client, log = self.log

        Task.detached(priority: .high) {
            // A display switch may be restarting the stream: wait so the frame really comes from `display`.
            await pendingRestart?.value
            guard capture.displayID == display.id else {
                log.error("capture not on display \(display.id, privacy: .public); dropping \(trigger.rawValue, privacy: .public) frame")
                Flight.rec("capture", "frame.dropped", ["request": .string(frameRequestId), "reason": "capture_display_mismatch",
                                                        "capture_display_id": .of(capture.displayID), "display_id": .of(display.id)])
                return
            }
            let requestedNs = MachClock.nowNs()
            let coverageChanged = capture.currentCoverage != (coverageTarget ?? display.quartzBounds)
            if coverageChanged { await capture.setCoverage(coverageTarget) }

            var frame = request.preferredFrame
            var settle = request.settle
            if let f = frame, !f.coveredRect.insetBy(dx: -1, dy: -1).contains(captureRegion) { frame = nil }
            if frame == nil, trigger == .postAction, settle == nil, lastInputNs > 0, requestedNs &- lastInputNs < 3_000_000_000 {
                // v1 daemon request after its own sleep: settle on our input time instead of a blind timeout.
                let settled = await capture.settledFrame(afterInputNs: max(lastInputNs, restartedNs), cap: legacySettle)
                frame = settled.frame
                settle = (settled.settleMs, settled.settled)
            }
            if frame == nil || !(frame!.coveredRect.insetBy(dx: -1, dy: -1).contains(captureRegion)) {
                frame = await capture.coveringFrame(captureRegion, timeout: coverageChanged ? 0.25 : 1.0)
            }
            if frame == nil, coverageTarget != nil {
                // Fallback: whole display (sourceRect could not be applied or produced no frame).
                await capture.setCoverage(nil)
                frame = await capture.coveringFrame(captureRegion, timeout: 0.3)
            }
            let waitedMs = MachClock.ms(from: requestedNs, to: MachClock.nowNs())
            guard let frame else {
                log.error("no frame available for \(trigger.rawValue, privacy: .public)")
                Flight.rec("capture", "frame.dropped", ["request": .string(frameRequestId), "reason": "no_frame",
                                                        "trigger": .string(trigger.rawValue), "waited_ms": .of(waitedMs)])
                return
            }

            // AX ∥ window inventory ∥ crop+scale; redaction is painted before the single JPEG encode.
            let includeAx = request.includeAx
            async let axTask: (AXSnapshot, Double) = Task.detached(priority: .high) {
                let t0 = MachClock.nowNs()
                if includeAx {
                    let snap = ax.snapshot(display: imageMapper, blocklist: blocklist)
                    return (snap, MachClock.ms(from: t0, to: MachClock.nowNs()))
                }
                // include_ax false: secure fields must still be masked; reuse a fresh snapshot's rects when possible.
                let app = NSWorkspace.shared.frontmostApplication
                let info = app.map { FrontmostAppInfo(name: $0.localizedName ?? "Unknown", bundleId: $0.bundleIdentifier, windowTitle: nil) }
                if !maskSecure || ax.recentSecureRects(maxAge: 1.0) != nil {
                    let rects = maskSecure ? (ax.recentSecureRects(maxAge: 1.0) ?? []) : []
                    return (AXSnapshot(frontmost: info, elements: [], secureFieldRects: rects, withheld: false, elapsedMs: 0),
                            MachClock.ms(from: t0, to: MachClock.nowNs()))
                }
                var snap = ax.snapshot(display: imageMapper, blocklist: blocklist, retainHandles: true)
                snap.elements = []
                return (snap, MachClock.ms(from: t0, to: MachClock.nowNs()))
            }.value
            async let windowsTask: [WindowSnapshot] = Task.detached(priority: .high) { WindowInventory.onScreenWindows() }.value
            let prepareStart = MachClock.nowNs()
            let prepared = FrameComposer.prepare(frame: frame, region: captureRegion, maxEdge: edge)
            let prepareMs = MachClock.ms(from: prepareStart, to: MachClock.nowNs())
            let (snapshot, axMs) = await axTask
            let windows = await windowsTask
            let finishStart = MachClock.nowNs()
            guard let prepared,
                  case let regions = RedactionPlanner.plan(displayBounds: prepared.region, imageSize: prepared.size, windows: windows,
                                                           secureFieldRects: snapshot.secureFieldRects, blocklist: blocklist,
                                                           maskSecureFields: maskSecure),
                  let encoded = FrameComposer.finish(prepared, regions: regions, quality: q) else {
                log.error("frame compose failed")
                Flight.rec("capture", "frame.dropped", ["request": .string(frameRequestId), "reason": "compose_failed"])
                return
            }
            let composeMs = prepareMs + MachClock.ms(from: finishStart, to: MachClock.nowNs())
            let timing = FrameTiming(capturedAtMs: MachClock.ms(frame.contentNs),
                                     frameAgeMs: MachClock.ms(from: frame.contentNs, to: MachClock.nowNs()),
                                     composeMs: composeMs, axMs: axMs, bytes: encoded.data.count)
            let meta = FrameMetaPayload(
                frameId: UUID().uuidString.lowercased(), mimeType: encoded.mimeType, displayId: display.id,
                width: Int(encoded.pixelSize.width), height: Int(encoded.pixelSize.height), trigger: trigger,
                frontmostApp: snapshot.frontmost, axElements: includeAx ? snapshot.elements : [],
                redactedRegions: regions.map(\.contractInfo), batchId: request.batchId, observationId: request.observationId,
                roi: request.roi?.array, basisFrameId: request.basisFrameId, settleMs: settle.map { ($0.ms * 10).rounded() / 10 },
                settled: settle?.settled, timing: timing)
            // Record the geometry before the frame leaves, so any action referring to it is mapped with it. ROI crops
            // never replace it: their coordinates are mapped back to the viewport by the daemon.
            if request.roi == nil {
                await MainActor.run { [weak self] in
                    guard let self, self.selectedDisplayID == display.id else { return }
                    self.frameGeometry = (display.id, mapper, encoded.pixelSize)
                    self.overlayModel.mapper = mapper
                }
            }
            client.sendScreenFrame(imageBytes: encoded.data, meta: meta)
            Flight.rec("capture", "frame.sent", [
                "request": .string(frameRequestId), "frame_id": .string(meta.frameId), "trigger": .string(trigger.rawValue),
                "display_id": .of(display.id), "region": Flight.rect(viewport), "capture_region": Flight.rect(captureRegion),
                "covered": Flight.rect(frame.coveredRect), "source_pixels": Flight.size(frame.pixelSize),
                "size": Flight.size(encoded.pixelSize), "mime": .string(encoded.mimeType), "bytes": .of(encoded.data.count),
                "quality": .of(q), "max_edge": .of(edge), "wait_ms": .of(waitedMs), "prepare_ms": .of(prepareMs),
                "compose_ms": .of(composeMs), "ax_ms": .of(axMs), "frame_age_ms": .of(timing.frameAgeMs),
                "ax_elements": .of(meta.axElements.count), "include_ax": .bool(includeAx), "batch_id": .of(request.batchId),
                "observation_id": .of(request.observationId), "settle_ms": .of(settle?.ms), "settled": .of(settle?.settled),
                "frontmost": .of(snapshot.frontmost?.name), "window_title": .of(snapshot.frontmost?.windowTitle),
                "redactions": .array(regions.map { ["reason": .string($0.reason), "pixel_rect": Flight.rect($0.pixelRect)] }),
            ])
            log.info("frame sent \(trigger.rawValue, privacy: .public) \(Int(encoded.pixelSize.width))x\(Int(encoded.pixelSize.height)) ax=\(meta.axElements.count) compose=\(composeMs, format: .fixed(precision: 1))ms")
        }
    }

    // MARK: Reactive reflex (§6.3)

    private func wireReactive() {
        let tap = self.tap, client = self.client
        reactive.onSyntheticCursor = { point in tap.noteSyntheticCursor(at: point) }
        reactive.onEvent = { event in client.send(MessageType.reactiveEvent, event) }
        reactive.onEnded = { [weak self] ended in
            client.send(MessageType.reactiveEnded, ended)
            Task { @MainActor in
                guard let self else { return }
                self.reactiveArmed = false
                self.updateTapArming()
                // Fresh verification evidence unless the user took over or the session is ending.
                if ended.reason.wantsVerificationFrame, ended.error != "session_stop", self.sessionState.isActive {
                    self.dispatchFrame(FrameRequest(trigger: .reactiveEnd, maxEdge: nil, quality: nil))
                }
            }
        }
    }

    private func startReactive(_ start: ReactiveStartPayload) {
        func reject(_ reason: ReactiveEndReason, _ error: String?) {
            log.notice("reactive.start \(start.reactiveId, privacy: .public) refused: \(reason.rawValue, privacy: .public) \(error ?? "", privacy: .public)")
            Flight.rec("reactive", "refused", ["reactive_id": .string(start.reactiveId), "reason": .string(reason.rawValue), "error": .of(error)])
            client.send(MessageType.reactiveEnded, ReactiveEndedPayload(
                reactiveId: start.reactiveId, reason: reason, actions: 0, misses: 0, staleRejected: 0, elapsedMs: 0, clicksPerMin: 0,
                reactionMeanMs: nil, reactionP50Ms: nil, reactionP95Ms: nil, error: error))
        }
        let limits: ReactiveLimits
        switch ReactiveLimits.validate(start, mode: mode) {
        case .success(let l): limits = l
        case .failure(let rejection):
            reject(rejection.reason, rejection.message)
            return
        }
        guard sessionState.isActive, let display = selectedDisplay, capture.isRunning else {
            reject(.error, "no active capture")
            return
        }
        if let id = start.displayId, id != display.id {
            reject(.windowChanged, "display \(id) is not the captured display \(display.id)")
            return
        }
        guard let viewport = frameGeometry.flatMap({ $0.displayID == display.id ? $0.mapper.displayBounds : nil }) else {
            reject(.error, "no frame has been sent for this display yet")
            return
        }
        reactiveArmed = true
        updateTapArming()
        reactive.start(ReactiveTargetEngine.Context(
            start: start, limits: limits, viewport: viewport, displayID: display.id, blocklist: settings.sensitiveBlocklist,
            maskSecureFields: settings.maskSecureFields, secureRects: ax.recentSecureRects(maxAge: 5) ?? []))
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
