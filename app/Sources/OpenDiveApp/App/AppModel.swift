// ABOUTME: Central coordinator: owns daemon supervision, IPC routing, perception, executor, takeover tap, audio and overlay.
// ABOUTME: Published UI state for the orb, its controls, menu bar, onboarding and settings. Kill/takeover paths never wait on the daemon.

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
    /// The orb's compact control popover is open.
    @Published var controlsOpen = false
    /// A reactive reflex run is active (orb shows the acting palette even between daemon states).
    @Published private(set) var reflexActive = false
    /// Bumped on every executed action / reactive hit: the orb emits a crisp pulse.
    @Published private(set) var orbPulse = 0
    /// Why the last turn stopped early or failed, pinned at the top of the transcript drawer until the next turn.
    @Published private(set) var pinnedTurnEnd: TurnEndNotice?
    /// Other apps' shortcuts that match the global hotkey (checked at launch, Settings open and hotkey changes).
    @Published private(set) var hotkeyConflicts: [HotkeyConflict] = []
    /// The default hotkey (⌥ ⇧ + Space) clashes with nothing on this Mac, so the warning can offer a one-click switch.
    @Published private(set) var defaultHotkeyIsFree = true
    // v1.4 Hermes bridge / presence.
    /// Background Hermes jobs, gateway health and the post-stop lockout (independent of foreground screen state).
    @Published private(set) var jobs = BackgroundJobStore()
    /// Source pill, notice chips and the job ring around the orb.
    @Published private(set) var orbAccents = OrbAccents()
    /// Origin of the run on screen when it was not started by the person at this Mac (Hermes CLI / WebUI / cron / MCP).
    @Published private(set) var autonomousSource: TaskSource?
    /// Why the hands-free mic is paused by a presence gate, nil when it is not.
    @Published private(set) var micPause: MicPauseReason?
    /// The Activity & Jobs section of the orb controls is expanded.
    @Published var jobsOpen = false
    /// Standby control link to the daemon (negotiated while idle so Hermes / MCP can reach OpenDive).
    @Published private(set) var standbyPhase: StandbyLink.Phase = .disconnected
    /// The daemon's `OPENDIVE_READY` capabilities (nil until it is ready).
    @Published private(set) var daemonCapabilities: [String]?
    /// Registers the global hotkey with the system (set by AppDelegate); returns the Carbon status.
    var registerHotkey: ((HotkeySpec) -> OSStatus)?

    /// OpenDive's voice is audible right now (published flag or the audio engine's live view, whichever is fresher).
    var isSpeakingNow: Bool { assistantSpeaking || audio.isPlayingTTS }

    /// The daemon negotiated v1.4: v1.4 fields and messages may be sent.
    var hermesBridge: Bool { Capability.hermesBridgeNegotiated(daemon: daemonCapabilities) }

    /// An autonomous Hermes / MCP desktop run is in progress (every physical-input takeover path is armed).
    var autonomousActive: Bool { AutonomousRunPolicy.isRunning(state: sessionState, source: autonomousSource) }

    var orbMood: OrbMood {
        OrbMood.resolve(state: sessionState, speaking: assistantSpeaking, reflexActive: reflexActive,
                        turnEnd: voiceCaption.turnEndSeverity)
    }

    /// 0…1 audio energy that drives the orb: OpenDive's own voice while speaking, otherwise the mic.
    func orbAudioLevel() -> Float {
        assistantSpeaking ? PCMCodec.meterLevel(rms: audio.ttsLevel) : level
    }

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
    /// v1.3 introspection + native commands, on their own queue (never the frame / AX / executor hot paths).
    private lazy var introspection = IntrospectionService(ax: ax)
    /// A reflex run arms mouse takeover regardless of the daemon's state (§6.3: HumanOverrideTap always armed).
    private var reactiveArmed = false { didSet { if reflexActive != reactiveArmed { reflexActive = reactiveArmed } } }
    private let audio = AudioEngine()
    private lazy var overlay = OverlayController(model: overlayModel)
    private let takeoverChip = TakeoverChipController()
    private let presenceMonitor = PresenceMonitor()
    private var presence = PresenceGatePolicy()
    /// The local session exists only because an autonomous run woke an idle app (capture on, mic never opened).
    private var autonomousWokeFromIdle = false
    private var lastHIDReportAt = Date.distantPast
    private var standby = StandbyLink() { didSet { if standbyPhase != standby.phase { standbyPhase = standby.phase } } }

    private var pendingStart = false
    /// Last non-empty assistant text of the current turn (reset by the user's next utterance): a turn-end explanation.
    private var turnAssistantEntryId: String?
    /// v1.3 `turn.outcome` waiting for the state transition that ends its turn.
    private var pendingOutcome: (outcome: TurnOutcomePayload, at: Date)?
    private var lastTurnEndAt: Date?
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
        wirePresence()
        audio.setTTSEnabled(settings.ttsEnabled)
        audio.setVoiceBargeIn(enabled: settings.voiceBargeIn)
        settings.$blocklist
            .sink { [weak self] names in
                let list = SensitiveAppBlocklist(names: names)
                self?.executor.setSensitiveBlocklist(list)
                self?.introspection.setBlocklist(list)
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.refreshDisplays() }
            .store(in: &cancellables)
        settings.$hermesEnabled.removeDuplicates()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.refreshAccents() } }
            .store(in: &cancellables)
    }

    // MARK: App lifecycle

    func launch() {
        overlay.rebuild()
        supervisor.apiKeyProvider = { KeychainStore.loadAPIKey() }
        supervisor.hermesKeyProvider = { KeychainStore.loadHermesAPIKey() }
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
    func toggleSession(trigger: SessionTrigger) {
        // Mic paused by the listening window / lock: the hotkey is "I'm back, listen", not "end the session".
        if sessionState.isActive, let pause = micPause, !pause.reopensAutomatically, !autonomousWokeFromIdle {
            wakeMic(via: trigger.rawValue)
            return
        }
        // The wire reason stays "user_hotkey" for every toggle (IPC contract unchanged); the flight log has the trigger.
        sessionState.isActive ? stopSession(reason: "user_hotkey", trigger: trigger) : startSession(trigger: trigger)
    }

    func startSession(trigger: SessionTrigger) {
        standby.userSessionStarted()
        if sessionState.isActive, autonomousWokeFromIdle {
            // The orb is up for a Hermes / MCP run: the person's own session starts on top of it (mic included).
            autonomousWokeFromIdle = false
            beginPresence()
            startAudio()
            if client.isConnected, let display = selectedDisplay { sendSessionStart(display: display) }
            return
        }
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
                                        "daemon_connected": .bool(client.isConnected), "trigger": .string(trigger.rawValue)])
        applyLocalState(.listening)
        overlayModel.setDisplay(display)
        overlay.rebuild()

        restartPerception(on: display)
        beginPresence()
        startAudio()
        if !AXIsProcessTrusted() { flash(ControlPermissionCopy().missingHint) }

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
        client.send(MessageType.sessionStart, SessionStartPayload.make(
            mode: mode, speed: speed, display: display.descriptor, pttEnabled: settings.pttEnabled,
            ttsEnabled: settings.ttsEnabled, daemonCapabilities: daemonCapabilities, hermes: settings.hermesSessionOptions))
    }

    /// - Parameter trigger: what really toggled the session off (the wire `reason` stays `user_hotkey` for every toggle).
    func stopSession(reason: String, notifyDaemon: Bool = true, trigger: SessionTrigger? = nil) {
        // .notice: every session end is attributable in the unified log (live test saw an unexplained "audio stopped").
        log.notice("session stop requested: reason=\(reason, privacy: .public) trigger=\(trigger?.rawValue ?? "-", privacy: .public) from state=\(self.sessionState.rawValue, privacy: .public)")
        Flight.rec("session", "stop", ["reason": .string(reason), "trigger": .of(trigger?.rawValue),
                                       "from_state": .string(sessionState.rawValue), "notify_daemon": .bool(notifyDaemon)])
        // Any human stop of an autonomous Hermes / MCP run shows the 8 s lockout at once (Esc × 2 already noted it).
        if reason != "app_quit" { noteHumanTookOver(kind: reason) }
        executor.abortCurrentBatch()
        reactive.abort(reason == "esc_esc" ? .escEsc : .sessionStop)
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
        pinnedTurnEnd = nil
        turnAssistantEntryId = nil
        pendingOutcome = nil
        lastTurnEndAt = nil
        captionTimer?.invalidate()
        captionTimer = nil
        aecFallbackNoticeShown = false
        voiceCaption = .hidden
        assistantSpeaking = false
        currentActivity = nil
        frameGeometry = nil
        followCandidate = nil
        autonomousWokeFromIdle = false
        autonomousSource = nil
        presence.sessionEnded()
        presenceMonitor.setMicPolling(false)
        captionTracker.micPaused = nil
        micPause = nil
        refreshAccents()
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

    // MARK: Voice responses

    /// Silence OpenDive's speech right now: local flush (<5 ms) + echo gate opened, then `audio.interrupt` to the daemon.
    func interruptSpeech(reason: AudioInterruptReason) {
        let flushMs = audio.interruptPlayback(reason: reason)
        client.send(MessageType.audioInterrupt, AudioInterruptPayload(reason: reason))
        log.notice("speech interrupted: reason=\(reason.rawValue, privacy: .public) flush=\(flushMs, privacy: .public) ms")
        if assistantSpeaking { assistantSpeaking = false }
        captionTracker.assistantSpeaking = false
        refreshCaption()
    }

    /// Voice responses on/off (Settings, menu bar, orb controls). Off silences any current speech immediately.
    func setTTSEnabled(_ enabled: Bool) {
        guard enabled != settings.ttsEnabled else { return }
        settings.ttsEnabled = enabled
        audio.setTTSEnabled(enabled) // off → local flush before anything else
        client.send(MessageType.sessionConfigUpdate, SessionConfigUpdatePayload(ttsEnabled: enabled))
        if !enabled { interruptSpeech(reason: .ttsMuted) }
        flash(enabled ? "Voice responses on" : "Voice responses off — replies appear as text")
    }

    func setVoiceBargeIn(_ enabled: Bool) {
        settings.voiceBargeIn = enabled
        audio.setVoiceBargeIn(enabled: enabled)
    }

    /// A plain click on the orb: stop talking if speaking, otherwise show / hide the controls.
    func orbClicked() {
        if sessionState.isActive, let pause = micPause, !pause.reopensAutomatically, !isSpeakingNow {
            wakeMic(via: "orb")
            return
        }
        let speaking = isSpeakingNow
        Flight.rec("orb", "click", ["speaking": .bool(speaking), "state": .string(sessionState.rawValue)])
        switch OrbClickPolicy.intent(speaking: speaking) {
        case .interruptSpeech: interruptSpeech(reason: .userClick)
        case .toggleControls: controlsOpen.toggle()
        }
    }

    /// Popover "Interrupt": stop speech, and stop whatever OpenDive is doing without ending the session.
    func interruptEverything() {
        if isSpeakingNow { interruptSpeech(reason: .userClick) }
        if isWorking || sessionState == .countdownBuffer || sessionState == .awaitingConfirmation {
            reactive.abort(.userOverride)
            togglePause()
        }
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
        if !micMuted, sessionState.isActive, !audio.isRunning {
            if let pause = micPause, !pause.reopensAutomatically { wakeMic(via: "unmute") } else { startAudio() }
        }
        refreshCaption()
        client.send(MessageType.sessionConfigUpdate, SessionConfigUpdatePayload(micMuted: micMuted))
    }

    func sendText(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if !sessionState.isActive { startSession(trigger: .text) }
        if voiceCaption.isTurnEndNotice { dismissTurnEnd(via: "typed_command") }
        // A typed command while paused is an implicit Resume (mirrors voice auto-resume).
        if sessionState == .pausedUserTakeover { resume(reason: "text_command") }
        presence.commandAccepted(at: Date())
        if let pause = micPause, !pause.reopensAutomatically, !autonomousWokeFromIdle { wakeMic(via: "typed_command") }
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
        presence.setBusy(presenceBusy, at: Date())
        refreshCaption()
    }

    private func updateTapArming() {
        let arming = TakeoverArming.resolve(state: sessionState, mode: mode, reflexActive: reactiveArmed, autonomous: autonomousActive)
        tap.setArming(mouseTakeover: arming.mouse, kill: arming.kill, keyboardTakeover: arming.keyboard)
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
                self.daemonCapabilities = info.capabilities
                Flight.rec("daemon", "capabilities", ["capabilities": .of(info.capabilities ?? []),
                                                      "hermes_bridge": .bool(self.hermesBridge)])
                self.client.connect(info: info, token: self.supervisor.token)
            }
        }
    }

    private func wireClient() {
        client.onConnectionChange = { [weak self] state in
            guard let self else { return }
            self.connection = state
            self.noteConnection(state)
            if state == .connected {
                self.daemonStatus = "Connected"
                self.pushSettingsToDaemon(includeAPIKey: true)
                self.client.send(MessageType.modelsStatusRequest, EmptyPayload())
                let userSession = self.pendingStart || self.sessionState.isActive
                if userSession, let display = self.selectedDisplay {
                    self.sendSessionStart(display: display)
                }
                // Standby: the open socket is the link Hermes / MCP reach OpenDive through (no mic, no capture). The
                // daemon registers it with its MCP broker on connect; nothing else is sent until the person starts.
                self.standby.connected(daemonCapabilities: self.daemonCapabilities)
                Flight.rec("standby", "link", ["phase": .string(self.standby.phase.rawValue), "user_session": .bool(userSession)])
            } else if state == .disconnected {
                self.applyStandby(self.standby.disconnected())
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
                let standbyEffects = standby.stateChanged(p, localState: sessionState)
                let turnEnded = [.thinking, .acting, .guiding].contains(sessionState) && p.state == .listening
                let wake = standbyEffects.contains { if case .wakeOrb = $0 { return true } else { return false } }
                noteRunSource(p)
                if autonomousWokeFromIdle, p.state == .listening, autonomousSource == nil {
                    // The run that woke an idle app is over and the person never started a session: back to standby.
                    Flight.rec("autonomous", "ended", ["reason": .of(p.reason)])
                    // The caption hides with the session, so the run's result goes to the orb's notice instead.
                    let summary = pendingOutcome?.outcome.message ?? p.message
                    pendingOutcome = nil
                    applyLocalState(.idle)
                    if let summary, !summary.isEmpty { flash(summary) }
                    return
                }
                applyLocalState(p.state) // IDLE triggers local teardown inside applyLocalState
                if wake { wakeForAutonomousRun(source: p.sourceValue) }
                if turnEnded { explainTurnEnd(p) }

            case MessageType.jobUpdate:
                applyJobUpdate(try EnvelopeCodec.payload(JobUpdatePayload.self, from: text))

            case MessageType.hermesStatus:
                let p = try EnvelopeCodec.payload(HermesStatusPayload.self, from: text)
                let wasAvailable = jobs.hermes.available
                jobs.apply(p)
                Flight.rec("hermes", "status", ["available": .bool(p.available), "mcp_active": .of(p.mcpActive),
                                                "rate_limited": .of(p.rateLimited), "detail": .of(p.detail)])
                if wasAvailable == false, p.available, settings.hermesEnabled { flash("Hermes back online") }
                refreshAccents()

            case MessageType.perceptionRequestFrame:
                let p = try EnvelopeCodec.payload(RequestFramePayload.self, from: text)
                // Read-only observe in standby (MCP desktop_observe): short-lived capture, never the mic.
                applyStandby(standby.frameRequested(at: Date(), sessionActive: sessionState.isActive || autonomousWokeFromIdle))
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

            case MessageType.introspectRequest:
                let request = try EnvelopeCodec.payload(IntrospectRequestPayload.self, from: text)
                let client = self.client
                Flight.rec("introspect", "request", ["request_id": .string(request.requestId), "kind": .string(request.kind.rawValue),
                                                     "query": .of(request.query), "element_id": .of(request.elementId),
                                                     "roi": request.roi.map { .array($0.map { .number(Double($0)) }) } ?? .null])
                introspection.handle(request) { result in client.send(MessageType.introspectResult, result) }

            case MessageType.turnOutcome:
                noteTurnOutcome(try EnvelopeCodec.payload(TurnOutcomePayload.self, from: text))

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
        switch p.role {
        case .user:
            // An accepted command: the listening window restarts, and the daemon gets a fresh HID-idle reading.
            presence.commandAccepted(at: Date())
            reportHIDIdle(force: true)
            turnAssistantEntryId = nil
            pinnedTurnEnd = nil // a new turn: the last stop reason is no longer current
        case .assistant where p.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false:
            turnAssistantEntryId = p.entryId
        default: break
        }
        if let index = transcript.firstIndex(where: { $0.id == p.entryId }) {
            if let text = p.text { transcript[index].text = isDelta ? transcript[index].text + text : text }
            if let tool = p.toolSummary { transcript[index].toolSummary = tool }
        } else if p.text?.isEmpty == false || p.toolSummary != nil {
            transcript.append(TranscriptEntry(id: p.entryId, role: p.role, text: p.text ?? "", toolSummary: p.toolSummary, time: Date()))
            if transcript.count > 400 { transcript.removeFirst(transcript.count - 400) }
        }
    }

    // MARK: Turn-end explanations

    /// A turn just ended (THINKING/ACTING → LISTENING): always say why — the model's question, its reply when voice is
    /// off, the daemon's stop summary, or a synthesized reason. Never a silent return to listening.
    private func explainTurnEnd(_ p: StateChangedPayload) {
        let assistantText = turnAssistantEntryId.flatMap { id in transcript.last { $0.id == id }?.text }
        // The daemon's turn.outcome (v1.3) wins over anything derived from the reason / transcript.
        let outcome = pendingOutcome.flatMap { Date().timeIntervalSince($0.at) < 10 ? $0.outcome : nil }
        pendingOutcome = nil
        lastTurnEndAt = Date()
        let notice = outcome.map { TurnEndNotice.make(outcome: $0, ttsEnabled: settings.ttsEnabled) }
            ?? TurnEndNotice.make(rawReason: p.reason, message: p.message, needsInput: p.needsInput,
                                  assistantText: assistantText, ttsEnabled: settings.ttsEnabled)
        turnAssistantEntryId = nil
        Flight.rec("turn", "end", [
            "reason": .of(p.reason), "message": .of(p.message), "needs_input": .of(p.needsInput),
            "shown": .bool(notice != nil), "severity": .of(notice?.severity.rawValue), "text": .of(notice?.text),
            "synthesized": .bool(notice.map { $0.text == $0.reason.fallbackText } ?? false),
            "had_assistant_text": .bool(assistantText?.isEmpty == false), "tts_enabled": .bool(settings.ttsEnabled),
            "outcome_status": .of(outcome?.status), "outcome_code": .of(outcome?.code),
        ])
        applyTurnEnd(notice, outcome: outcome)
    }

    /// v1.3 `turn.outcome`: arrives just before the `state.changed` that ends the turn. Kept for that transition; if
    /// the transition already happened (reordering), it replaces the explanation shown for it.
    private func noteTurnOutcome(_ outcome: TurnOutcomePayload) {
        Flight.rec("turn", "outcome", ["turn_id": .string(outcome.turnId), "status": .string(outcome.status),
                                       "code": .string(outcome.code), "message": .string(outcome.message),
                                       "completed": .of(outcome.completed), "remaining": .of(outcome.remaining),
                                       "retryable": .bool(outcome.retryable), "actions": .of(outcome.actions),
                                       "elapsed_ms": .of(outcome.elapsedMs)])
        if let ended = lastTurnEndAt, Date().timeIntervalSince(ended) < 2, !isWorking, sessionState.isActive {
            applyTurnEnd(TurnEndNotice.make(outcome: outcome, ttsEnabled: settings.ttsEnabled), outcome: outcome)
        } else {
            pendingOutcome = (outcome, Date())
        }
    }

    private func applyTurnEnd(_ notice: TurnEndNotice?, outcome: TurnOutcomePayload?) {
        captionTracker.observeTurnEnd(notice, at: Date())
        pinnedTurnEnd = notice.flatMap { $0.severity == .stopped || $0.severity == .error ? $0 : nil }
        if notice?.severity == .error || outcome?.statusValue == .completed { orbPulse &+= 1 } // red flash / done pulse
        refreshCaption()
    }

    /// Daemon WebSocket down mid-session: say so until it is back (the supervisor restarts it; the client reconnects
    /// and re-sends session.start).
    private func noteConnection(_ state: DaemonClient.ConnectionState) {
        let down: String? = state == .connected || !sessionState.isActive ? nil : "OpenDive backend disconnected — reconnecting…"
        guard down != captionTracker.backendDown else { return }
        let wasDown = captionTracker.backendDown != nil
        captionTracker.backendDown = down
        Flight.rec("ipc", down == nil ? "backend.restored" : "backend.lost", ["state": .string(String(describing: state)),
                                                                             "session_active": .bool(sessionState.isActive)])
        if down == nil, wasDown, sessionState.isActive { flash("Backend reconnected") }
        refreshCaption()
    }

    /// Dismiss button, a typed command, or Esc.
    func dismissTurnEnd(via source: String = "button") {
        guard captionTracker.activeTurnEnd != nil else { return }
        captionTracker.dismissTurnEnd()
        Flight.rec("turn", "notice.dismissed", ["via": .string(source)])
        refreshCaption()
    }

    // MARK: Global hotkey

    /// Registers `spec` with the system, logs the result, and re-checks other apps' shortcuts for a clash.
    func applyHotkey(_ spec: HotkeySpec) {
        let status = registerHotkey?(spec)
        Flight.rec("hotkey", "register", ["hotkey": .string(spec.displayString), "key_code": .of(Int(spec.keyCode)),
                                          "modifiers": .of(Int(spec.carbonModifiers)), "status": .of(status.map(Int.init)),
                                          "result": .string(GlobalHotkeyStatus.describe(status))])
        if let status, status != noErr { flash("Couldn't register \(spec.displayString) (\(GlobalHotkeyStatus.describe(status)))") }
        refreshHotkeyConflicts()
    }

    /// Reads other apps' shortcut preferences once (≈1 ms, never on an input path) and publishes any clash.
    func refreshHotkeyConflicts() {
        let spec = settings.hotkey
        let known = HotkeyConflictScanner.knownShortcuts()
        let found = HotkeyConflicts.find(spec, in: known)
        if found != hotkeyConflicts { hotkeyConflicts = found }
        let defaultFree = HotkeyConflicts.find(.default, in: known).isEmpty
        if defaultFree != defaultHotkeyIsFree { defaultHotkeyIsFree = defaultFree }
        Flight.rec("hotkey", "conflicts", ["hotkey": .string(spec.displayString),
                                           "conflicts": .array(found.map { .string("\($0.appName): \($0.action)") })])
    }

    /// One click from the conflict warning: move to the new default.
    func switchToDefaultHotkey() {
        settings.hotkey = .default
        applyHotkey(.default)
        flash("Shortcut is now \(HotkeySpec.default.displayString)")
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
            syntheticPath: { from, to in tap.setSyntheticPath(from: from, to: to) },
            clicked: { point, button, clicks in
                Task { @MainActor in overlayModel.click(at: point, button: button, clicks: clicks) }
            },
            elementFrame: { [introspection] id in id.hasPrefix("x") ? introspection.liveFrame(of: id) : ax.liveFrame(of: id) },
            uiChangeSince: { start in capture.changedFraction(since: start) },
            actionStarted: { [weak self] action in
                let label = WorkingStatus.label(for: action)
                Task { @MainActor in
                    self?.orbPulse &+= 1
                    self?.showActivity(label)
                }
            },
            menuSelect: { [introspection] path, menuId in try introspection.menuSelect(path: path, menuId: menuId) },
            axAction: { [introspection] id, action, value in try introspection.axAction(elementId: id, action: action, value: value) }
        )
        let executor = self.executor
        let client = self.client
        let log = self.log
        log.notice("""
            action.execute batch=\(payload.batchId, privacy: .public) mode=\(currentMode.rawValue, privacy: .public) \
            n=\(payload.actions.count, privacy: .public): \(ActionLogFormatter.summary(payload), privacy: .public)
            """)
        Task.detached(priority: .high) {
            await FramePipeline.executeAndPush(
                payload, mode: currentMode, mapper: mapper, hooks: hooks, executor: executor, capture: capture, client: client,
                followDisplay: { await MainActor.run { [weak self] in self?.followFrontmostDisplayNow(.afterFocusApp) ?? false } },
                dispatch: { request in await MainActor.run { [weak self] in self?.dispatchFrame(request) } })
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
            Task { @MainActor in
                self.noteHumanTookOver(kind: kind.rawValue)
                self.applyLocalState(.pausedUserTakeover)
            }
        }
        tap.onEmergencyKill = { [weak self] in
            guard let self else { return }
            self.reactive.abort(.escEsc)
            let aborted = self.executor.abortCurrentBatch()
            self.audio.stopPlayback()
            self.client.send(MessageType.userOverride, UserOverridePayload(kind: .escEsc, abortedBatchId: aborted?.batchId,
                                                                           lastCompletedIndex: aborted?.lastCompletedIndex))
            Task { @MainActor in
                self.noteHumanTookOver(kind: OverrideKind.escEsc.rawValue)
                self.stopSession(reason: "esc_esc")
            }
        }
        // A single physical Esc while OpenDive is talking silences it (Esc × 2 still ends the session).
        tap.onEscape = { [weak self] in
            guard let self else { return }
            if self.audio.isPlayingTTS {
                Task { @MainActor in self.interruptSpeech(reason: .userHotkey) }
            } else {
                Task { @MainActor in self.dismissTurnEnd(via: "esc") }
            }
        }
        tap.onPushToTalk = { [weak self] down in
            guard let self else { return }
            Task { @MainActor in
                // Hands-free with the mic paused by the listening window / lock: holding Fn brings it back.
                if down, !self.settings.pttEnabled, self.sessionState.isActive, let pause = self.micPause,
                   !pause.reopensAutomatically, !self.autonomousWokeFromIdle {
                    self.wakeMic(via: "fn")
                    return
                }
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
        // Audio thread: playback is already flushed locally; tell the daemon to stop synthesising this reply.
        audio.onBargeIn = { [weak self] in
            client.send(MessageType.audioInterrupt, AudioInterruptPayload(reason: .userBargeIn))
            Task { @MainActor in
                guard let self else { return }
                self.assistantSpeaking = false
                self.captionTracker.assistantSpeaking = false
                self.refreshCaption()
            }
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
                self.presenceTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        captionTimer = timer
    }

    private func startAudio() {
        startCaptionTimer()
        // A presence gate holds the mic closed; it reopens through `wakeMic` / the gate lifting.
        guard micPause == nil, !autonomousWokeFromIdle else { return }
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
                                     previous: previousRegion, framing: .tight)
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
        let introspection = self.introspection

        Task.detached(priority: .high) {
            // A display switch may be restarting the stream: wait so the frame really comes from `display`.
            await pendingRestart?.value
            guard capture.displayID == display.id else {
                log.error("capture not on display \(display.id, privacy: .public); dropping \(trigger.rawValue, privacy: .public) frame")
                Flight.rec("capture", "frame.dropped", ["request": .string(frameRequestId), "reason": "capture_display_mismatch",
                                                        "capture_display_id": .of(capture.displayID), "display_id": .of(display.id)])
                return
            }
            let job = FrameJob(request: request, display: display, viewport: viewport, captureRegion: captureRegion, mapper: mapper,
                               imageMapper: imageMapper, coverageTarget: coverageTarget, edge: edge, quality: q, blocklist: blocklist,
                               maskSecure: maskSecure, legacySettle: legacySettle, lastInputNs: lastInputNs, restartedNs: restartedNs,
                               frameRequestId: frameRequestId)
            let executor = self.executor
            await FramePipeline.produce(job, capture: capture, ax: ax, client: client,
                                        onFrontmost: { executor.noteObservedFrontmost(bundleId: $0?.bundleId) },
                                        onSent: { introspection.noteFrame($0) }) { size in
                await MainActor.run { [weak self] in
                    guard let self, self.selectedDisplayID == display.id else { return }
                    self.frameGeometry = (display.id, mapper, size)
                    self.overlayModel.mapper = mapper
                }
            }
        }
    }

    // MARK: Reactive reflex (§6.3)

    private func wireReactive() {
        let tap = self.tap, client = self.client
        reactive.onSyntheticCursor = { point in tap.noteSyntheticCursor(at: point) }
        reactive.onEvent = { [weak self] event in
            client.send(MessageType.reactiveEvent, event)
            Task { @MainActor in self?.orbPulse &+= 1 }
        }
        reactive.onEnded = { [weak self] ended in
            client.send(MessageType.reactiveEnded, ended)
            Task { @MainActor in
                guard let self else { return }
                self.reactiveArmed = false
                self.updateTapArming()
                // Fresh verification evidence unless the user took over or the session is ending.
                if ended.reason.wantsVerificationFrame, self.sessionState.isActive {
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

// MARK: - v1.4 Hermes bridge: background jobs, autonomous runs, takeover lockout

extension AppModel {
    /// Something the person should see even with the standby orb hidden: an autonomous run or its post-stop lockout.
    var orbNeedsAttention: Bool { autonomousActive || jobs.lockoutUntilMs != nil }

    /// `state.changed.source` / `lockout_until_ms`: remember who is driving and any lockout, before the state applies.
    fileprivate func noteRunSource(_ p: StateChangedPayload) {
        if p.source != nil {
            let source = p.sourceValue
            autonomousSource = source?.isAutonomous == true ? source : nil
        } else if p.state == .listening || p.state == .idle || p.state == .pausedUserTakeover {
            autonomousSource = nil
        }
        if let until = p.lockoutUntilMs {
            jobs.noteLockout(untilMs: until)
            scheduleLockoutExpiry()
        }
        if p.source != nil || p.activeJobId != nil {
            Flight.rec("autonomous", "state", ["state": .string(p.state.rawValue), "source": .of(p.source),
                                               "active_job_id": .of(p.activeJobId), "lockout_until_ms": .of(p.lockoutUntilMs.map(Int.init))])
        }
        refreshAccents()
    }

    /// An autonomous run reached an idle app: show the orb where the user left it, start capture for the daemon's
    /// frames, arm every takeover path. Never opens the microphone.
    fileprivate func wakeForAutonomousRun(source: TaskSource?) {
        autonomousWokeFromIdle = true
        guard let display = selectedDisplay else { return }
        frameGeometry = nil
        overlayModel.setDisplay(display)
        overlay.rebuild()
        restartPerception(on: display)
        startCaptionTimer()
        client.send(MessageType.sessionConfigUpdate, SessionConfigUpdatePayload(display: display.descriptor))
        let badge = OrbSourceBadge.label(for: source) ?? "Hermes Task"
        log.notice("autonomous wake: source=\(source?.rawValue ?? "-", privacy: .public) display=\(display.id, privacy: .public)")
        Flight.rec("autonomous", "wake", ["source": .of(source?.rawValue), "display_id": .of(display.id)])
        flash("\(badge) · move the mouse or press Esc twice to take over")
        updateTapArming()
        refreshAccents()
    }

    /// A physical takeover / Esc × 2: during an autonomous run the 8 s lockout shows at once ("Taken over — returned to
    /// you"); the daemon's `lockout_until_ms` replaces it when it arrives.
    fileprivate func noteHumanTookOver(kind: String) {
        guard autonomousActive else { return }
        Flight.rec("autonomous", "taken_over", ["kind": .string(kind), "source": .of(autonomousSource?.rawValue)])
        jobs.beginLocalLockout(nowMs: Date().epochMs)
        autonomousSource = nil
        scheduleLockoutExpiry()
        refreshAccents()
    }

    private func scheduleLockoutExpiry() {
        guard let until = jobs.lockoutUntilMs else { return }
        let delay = max(0.05, Double(until - Date().epochMs) / 1000 + 0.05)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.refreshAccents() }
    }

    fileprivate func applyJobUpdate(_ p: JobUpdatePayload) {
        let transition = jobs.apply(p)
        Flight.rec("job", "update", ["job_id": .string(p.jobId), "status": .string(p.status), "title": .string(p.title),
                                     "progress_pct": .of(p.progressPct), "source": .of(p.source), "error": .of(p.error),
                                     "artifacts": .of(p.artifactPaths.count), "transition": .string(String(describing: transition))])
        switch transition {
        case .started:
            flash("Hermes started · \(p.title)")
        case .finished(.completed):
            Earcons.play(.jobDone)
            orbPulse &+= 1
            flash("Hermes finished · \(p.title)")
        case .finished(.failed):
            flash("Hermes job failed · \(p.title)")
        case .finished(.cancelled):
            flash("Cancelled · \(p.title)")
        case .updated where p.statusValue == .needsInput:
            jobsOpen = true
            flash("Hermes needs your input · \(p.title)")
        default:
            break
        }
        refreshAccents()
    }

    /// Drawer Cancel: sends `job.cancel`; the row shows "Cancelling…" until the terminal `job.update` arrives.
    func cancelJob(_ jobId: String) {
        guard hermesBridge, client.isConnected else {
            flash("Hermes bridge unavailable — the daemon is not connected")
            return
        }
        guard jobs.markCancelRequested(jobId) else { return }
        Flight.rec("job", "cancel", ["job_id": .string(jobId)])
        client.send(MessageType.jobCancel, JobCancelPayload(jobId: jobId, reason: "user_cancel"))
    }

    /// Drawer Steer: sends `job.steer` to the running job (never a duplicate run). Returns false when not sent.
    @discardableResult
    func steerJob(_ jobId: String, instruction: String) -> Bool {
        guard hermesBridge, client.isConnected else {
            flash("Hermes bridge unavailable — the daemon is not connected")
            return false
        }
        let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard jobs.noteSteer(jobId, instruction: text) else { return false }
        Flight.rec("job", "steer", ["job_id": .string(jobId), "chars": .of(text.count)])
        client.send(MessageType.jobSteer, JobSteerPayload(jobId: jobId, instruction: text))
        return true
    }

    func clearCompletedJobs() {
        jobs.clearCompleted()
        refreshAccents()
    }

    /// Artifact chip: reveal (never open or run) the file in Finder. Only absolute, existing paths.
    func revealArtifact(_ path: String) {
        let expanded = (path as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return }
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            flash("File not found · \(url.lastPathComponent)")
            return
        }
        Flight.rec("job", "reveal_artifact", ["name": .string(url.lastPathComponent)])
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Recomputes the orb's source pill / chips / job ring (cheap; called on every relevant change and the 5 Hz tick).
    func refreshAccents() {
        let now = Date().epochMs
        if let until = jobs.lockoutUntilMs, until <= now { jobs.expireLockout(nowMs: now) }
        let accents = OrbAccents.resolve(
            autonomousSource: autonomousActive ? autonomousSource : nil, hermesEnabled: settings.hermesEnabled && hermesBridge,
            hermes: jobs.hermes, lockoutRemainingS: jobs.lockoutRemainingS(nowMs: now), micPause: micPause,
            activeJobs: jobs.activeCount, jobProgress: jobs.aggregateProgress)
        if accents != orbAccents { orbAccents = accents }
    }
}

// MARK: - Presence gates + listening window

extension AppModel {
    /// The listening window is frozen while OpenDive works, an autonomous run drives the desktop, or it is talking.
    fileprivate var presenceBusy: Bool { isWorking || sessionState == .guiding || autonomousActive || assistantSpeaking }

    fileprivate func wirePresence() {
        presence = PresenceGatePolicy(windowSeconds: settings.listeningWindowSeconds, ambientGateEnabled: settings.ambientGateEnabled,
                                      pttEnabled: settings.pttEnabled)
        presenceMonitor.onScreenLocked = { [weak self] locked in
            guard let self else { return }
            self.applyPresence(self.presence.setScreenLocked(locked, at: Date()))
        }
        presenceMonitor.onDisplayAsleep = { [weak self] asleep in
            guard let self else { return }
            self.applyPresence(self.presence.setDisplayAsleep(asleep, at: Date()))
        }
        presenceMonitor.onOtherMicActive = { [weak self] active in
            guard let self else { return }
            self.applyPresence(self.presence.setOtherMicActive(active, at: Date()))
        }
        presenceMonitor.start()
        Publishers.Merge3(settings.$listeningWindowSeconds.map { _ in () }, settings.$ambientGateEnabled.map { _ in () },
                          settings.$pttEnabled.map { _ in () })
            .dropFirst(3)
            .sink { [weak self] in DispatchQueue.main.async { self?.presenceSettingsChanged() } }
            .store(in: &cancellables)
    }

    private func presenceSettingsChanged() {
        let before = presence.pauseReason
        presence.windowSeconds = settings.listeningWindowSeconds
        presence.ambientGateEnabled = settings.ambientGateEnabled
        presence.pttEnabled = settings.pttEnabled
        if sessionState.isActive, !autonomousWokeFromIdle { presenceMonitor.setMicPolling(settings.ambientGateEnabled) }
        applyPresence(before != nil && presence.pauseReason == nil ? [.reopenMic] : [])
    }

    /// Session start (by the person): fresh window, mic-user polling, an initial HID-idle reading for the daemon.
    fileprivate func beginPresence() {
        presence.windowSeconds = settings.listeningWindowSeconds
        presence.ambientGateEnabled = settings.ambientGateEnabled
        presence.pttEnabled = settings.pttEnabled
        applyPresence(presence.sessionStarted(at: Date()))
        presenceMonitor.setMicPolling(settings.ambientGateEnabled)
        reportHIDIdle(force: true)
    }

    /// Hotkey / Fn / orb / typed command while the window or a lock paused the mic.
    fileprivate func wakeMic(via source: String) {
        Flight.rec("presence", "wake", ["via": .string(source), "reason": .of(micPause?.rawValue)])
        applyPresence(presence.wake(at: Date()))
    }

    fileprivate func applyPresence(_ effects: [PresenceEffect]) {
        let reason = presence.pauseReason
        if reason != micPause { micPause = reason }
        captionTracker.micPaused = reason?.caption
        for effect in effects {
            switch effect {
            case .closeMic(let why):
                log.notice("hands-free mic paused: \(why.rawValue, privacy: .public)")
                Flight.rec("presence", "mic_paused", ["reason": .string(why.rawValue)])
                audio.stop()
                if why == .listeningWindow { Earcons.play(.micPaused) }
            case .reopenMic:
                guard sessionState.isActive, !autonomousWokeFromIdle, micPause == nil else { continue }
                log.notice("hands-free mic resumed")
                Flight.rec("presence", "mic_resumed", [:])
                Earcons.play(.micResumed)
                startAudio()
            case .report(var payload):
                guard hermesBridge, client.isConnected else { continue }
                if payload.hidIdleS == nil { payload.hidIdleS = PresenceMonitor.hidIdleSeconds() }
                client.send(MessageType.presenceUpdate, payload)
            }
        }
        refreshAccents()
        refreshCaption()
    }

    /// 5 Hz while a session runs: busy edges, window expiry, periodic HID idle, lockout countdown.
    fileprivate func presenceTick() {
        let now = Date()
        presence.setBusy(presenceBusy, at: now)
        let effects = presence.tick(at: now)
        if !effects.isEmpty { applyPresence(effects) }
        reportHIDIdle(force: false)
        refreshAccents()
    }

    /// `presence.update {hid_idle_s}` at utterance start and every 10 s while listening (v1.4 daemons only).
    fileprivate func reportHIDIdle(force: Bool) {
        let now = Date()
        guard hermesBridge, client.isConnected, sessionState.isActive, micPause == nil,
              force || now.timeIntervalSince(lastHIDReportAt) >= 10 else { return }
        lastHIDReportAt = now
        client.send(MessageType.presenceUpdate, PresenceUpdatePayload(hidIdleS: PresenceMonitor.hidIdleSeconds(), tsMs: now.epochMs))
    }
}

#if DEBUG
extension AppModel {
    /// `--render-previews`: sample Hermes jobs, gateway status and accents (v1.4 surfaces) without a daemon.
    func seedHermesPreview() {
        daemonCapabilities = Capability.all
        let t = Date().epochMs
        for update in [
            JobUpdatePayload(jobId: "j1", status: .progress, title: "Compare Thunderbolt 5 docks", detail: "Checking 140W charging specs",
                             progressPct: 45, source: .opendive, tsMs: t),
            JobUpdatePayload(jobId: "j2", status: .running, title: "Nightly inbox digest", detail: "Summarising 38 unread threads",
                             canSteer: false, source: .hermesCron, tsMs: t),
            JobUpdatePayload(jobId: "j3", status: .completed, title: "Draft reply to Priya", summary: "Draft saved: reply-priya.md",
                             artifactPaths: ["/Users/Shared/reply-priya.md"], source: .opendive, tsMs: t),
        ] { jobs.apply(update) }
        jobs.noteSteer("j1", instruction: "Only docks under $300 with 140W PD")
        jobs.apply(HermesStatusPayload(available: true, url: HermesSessionOptions.defaultURL, model: "deepseek/deepseek-v4.1-flash-1214",
                                       mcpActive: true, rateLimited: true))
        autonomousSource = .hermesCron
        jobsOpen = true
        orbAccents = OrbAccents.resolve(autonomousSource: .hermesCron, hermesEnabled: true, hermes: jobs.hermes, lockoutRemainingS: nil,
                                        micPause: .otherMicActive, activeJobs: jobs.activeCount, jobProgress: jobs.aggregateProgress)
    }
}
#endif

// MARK: - Standby link (Batch 2)

extension AppModel {
    fileprivate func applyStandby(_ effects: [StandbyEffect]) {
        for effect in effects {
            switch effect {
            case .startCapture:
                startStandbyCapture()
            case .stopCapture:
                stopStandbyCapture()
            case .wakeOrb, .settle:
                break // applied by the state.changed route (wakeForAutonomousRun / teardown)
            }
        }
    }

    private func startStandbyCapture() {
        guard let display = selectedDisplay else { return }
        Flight.rec("standby", "capture_start", ["display_id": .of(display.id)])
        frameGeometry = nil
        captureRestartedAt = Date()
        let previous = perceptionTask
        perceptionTask = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            await self.startPerception(on: display)
        }
        scheduleStandbyCaptureCheck()
    }

    private func scheduleStandbyCaptureCheck() {
        DispatchQueue.main.asyncAfter(deadline: .now() + StandbyLink.captureGrace + 0.1) { [weak self] in
            guard let self else { return }
            let effects = self.standby.tick(at: Date())
            if effects.isEmpty, self.standby.standbyCaptureActive { self.scheduleStandbyCaptureCheck() }
            self.applyStandby(effects)
        }
    }

    private func stopStandbyCapture() {
        guard !sessionState.isActive, !autonomousWokeFromIdle else { return } // a session / run owns capture now
        Flight.rec("standby", "capture_stop", [:])
        let pending = perceptionTask
        perceptionTask = nil
        frameGeometry = nil
        let capture = self.capture
        Task { await pending?.value; await capture.stop() }
    }

    /// Settings saved or cleared the Hermes key: it travels in the launch line, so restart the daemon when idle.
    func hermesKeyChanged() {
        if sessionState.isActive {
            flash("Hermes key saved · applies when the daemon restarts")
        } else {
            flash("Hermes key saved · restarting the local daemon")
            restartDaemon()
        }
    }
}
