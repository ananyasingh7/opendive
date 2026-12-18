// ABOUTME: `--v11-integration <report>`: spawns the REAL Python opendive-daemon (upstream URL pointed at a local scripted
// ABOUTME: OpenRouter stand-in) and drives two turns through the production FramePipeline: full frame, ROI, post_action_push,
// ABOUTME: then reactive_click → reactive.start → ReactiveTargetEngine (DRY RUN: zero CGEvents) → reactive.ended → reactive_end frame,
// ABOUTME: then v1.3 read-only introspection (menu bar, OCR, AX subtree) and turn.outcome for every turn.

import AppKit
import Foundation
import Network
import OpenDiveCore
import os

@MainActor
enum V11Integration {
    static func request(from args: [String] = CommandLine.arguments) -> String? {
        guard let flag = args.firstIndex(of: "--v11-integration"), flag + 1 < args.count else { return nil }
        return args[flag + 1]
    }

    private static let log = Logger(subsystem: "com.opendive.app", category: "v11")

    /// Runs the real daemon code unmodified; only `harness.API` (the upstream LLM base URL) is replaced at runtime.
    private static let launcher = """
    # Written by OpenDive --v11-integration. Runs the real opendive_daemon; only the upstream LLM URL is redirected.
    import os, sys
    import opendive_daemon.harness as harness
    harness.API = os.environ["OPENDIVE_INTEGRATION_API"]
    from opendive_daemon.main import main
    sys.argv = ["opendive-daemon"] + sys.argv[1:]
    main()
    """

    /// Daemon `ReactiveClick` arguments (strict Pydantic): absent magenta, 3 actions max, 1.5 s timeout.
    static let reactiveArguments = #"{"mode":"color_blob","roi":[0,0,1000,1000],"signature":{"rgb":[255,0,255],"tolerance":4,"min_area_px":64},"action":{"tool":"mouse_click"},"max_actions":3,"max_cpm":120,"timeout_ms":1500,"stop_on":{"count":3}}"#

    // swiftlint:disable:next function_body_length
    static func run(reportPath: String) async -> Bool {
        var lines: [String] = []
        var failures = 0
        func note(_ line: String) {
            lines.append(line)
            log.notice("\(line, privacy: .public)")
        }
        func check(_ ok: Bool, _ line: String) {
            if !ok { failures += 1 }
            note("\(ok ? "PASS" : "FAIL") \(line)")
        }
        defer { try? (lines.joined(separator: "\n") + "\nRESULT: \(failures == 0 ? "all checks passed" : "\(failures) check(s) failed")\n")
            .write(toFile: reportPath, atomically: true, encoding: .utf8) }

        FlightRecorder.app.isEnabled = true
        let work = URL(fileURLWithPath: (reportPath as NSString).deletingLastPathComponent).appendingPathComponent("v11-work")
        try? FileManager.default.removeItem(at: work)
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let daemonLogs = work.appendingPathComponent("daemon-logs")

        guard let uv = DaemonSupervisor.locateUV(), let daemonDir = DaemonSupervisor.locateDaemonDirectory(override: "") else {
            check(false, "uv or daemon/ not found (set OPENDIVE_DAEMON_DIR)")
            return false
        }
        guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else {
            check(false, "needs Accessibility + Screen Recording for this build")
            return false
        }

        // 1. Scripted OpenRouter stand-in.
        let llm = FakeOpenRouter(script: [
            ("inspect_region", #"{"x1":250,"y1":250,"x2":750,"y2":750,"reason":"Read the dense middle region"}"#),
            ("wait", #"{"ms":150,"reason":"Let the UI settle"}"#),
            ("task_complete", #"{"summary":"Integration check complete."}"#),
            // Turn 2: one bounded reflex. Magenta is chosen to be absent, so the dry run ends by timeout; detections (if
            // any) are counted without posting input either way.
            ("reactive_click", Self.reactiveArguments),
            ("task_complete", #"{"summary":"Reactive integration check complete."}"#),
            // Turn 3 (v1.3, read-only): menu bar, on-device OCR, AX subtree. No input is posted.
            ("discover_commands", #"{"query":"window"}"#),
            ("read_screen_text", #"{}"#),
            ("inspect_ui", #"{"all_roles":true}"#),
            ("task_complete", #"{"summary":"Introspection integration check complete."}"#),
        ])
        guard let llmPort = await llm.start() else {
            check(false, "fake OpenRouter did not start")
            return false
        }
        defer { llm.stop() }

        // 2. Real daemon.
        let launcherURL = work.appendingPathComponent("opendive_daemon_v11_launcher.py")
        try? launcher.write(to: launcherURL, atomically: true, encoding: .utf8)
        let proc = Process()
        proc.executableURL = uv
        proc.arguments = ["run", "--project", daemonDir.path, "python", launcherURL.path, "--port", "0", "--token-stdin"]
        proc.currentDirectoryURL = daemonDir
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = DaemonSupervisor.augmentedPATH(env["PATH"])
        env["OPENDIVE_INTEGRATION_API"] = "http://127.0.0.1:\(llmPort)/api/v1"
        env["OPENDIVE_LOG_DIR"] = daemonLogs.path
        env.removeValue(forKey: "OPENROUTER_API_KEY")
        proc.environment = env
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        proc.standardInput = stdin
        proc.standardOutput = stdout
        proc.standardError = stderr
        let output = LineCollector()
        stdout.fileHandleForReading.readabilityHandler = { output.append(stdout: $0.availableData) }
        stderr.fileHandleForReading.readabilityHandler = { output.append(stderr: $0.availableData) }
        do { try proc.run() } catch {
            check(false, "daemon spawn failed: \(error.localizedDescription)")
            return false
        }
        defer {
            try? stdin.fileHandleForWriting.close() // stdin EOF → daemon exits
            let deadline = Date().addingTimeInterval(3)
            while proc.isRunning, Date() < deadline { usleep(50_000) }
            if proc.isRunning { proc.terminate() }
        }
        let token: String
        do { token = try Handshake.generateToken() } catch {
            check(false, "token generation failed")
            return false
        }
        stdin.fileHandleForWriting.write(Data(Handshake.stdinLine(token: token, openRouterAPIKey: "sk-or-v11-integration-fake").utf8))

        var ready: ReadyInfo?
        let readyDeadline = Date().addingTimeInterval(240)
        while ready == nil, Date() < readyDeadline, proc.isRunning {
            for line in output.takeStdoutLines() { if let info = try? Handshake.parseReadyLine(line) { ready = info } }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard let ready else {
            check(false, "daemon READY not received; stderr tail: \(output.stderrTail(12))")
            return false
        }
        let caps = Set(ready.capabilities ?? [])
        check(caps.isSuperset(of: Set(Capability.core)),
              "OPENDIVE_READY capabilities parsed: \(ready.capabilities ?? []) (protocol \(ready.protocolVersion))")

        // 3. App side: production capture/AX/executor/client.
        let displays = DisplayCatalog.all()
        let front = DisplayCatalog.frontmostWindow()
        let display = front.flatMap { f in DisplayCatalog.displayID(containing: f.bounds, in: displays) }
            .flatMap { id in displays.first { $0.id == id } } ?? DisplayCatalog.defaultDisplay() ?? displays[0]
        let capture = ScreenCaptureEngine()
        let ax = AXSnapshotter()
        let executor = ActionExecutor()
        let client = DaemonClient()
        do { try await capture.start(displayID: display.id) } catch {
            check(false, "capture start failed: \(error.localizedDescription)")
            return false
        }
        defer { Task { await capture.stop() } }
        let session = HarnessSession(display: display, capture: capture, ax: ax, executor: executor, client: client)
        let inputBaselineNs = executor.lastInputNs
        client.onText = { text in Task { @MainActor in session.route(text) } }
        client.onConnectionChange = { state in Task { @MainActor in session.connection(state) } }
        client.connect(info: ready, token: token)
        for _ in 0..<100 where !session.connected { try? await Task.sleep(nanoseconds: 50_000_000) }
        check(session.connected, "WebSocket connected with bearer token")
        guard session.connected else { return false }

        client.send(MessageType.sessionConfigUpdate, SessionConfigUpdatePayload(localTextLog: true))
        client.send(MessageType.sessionStart, SessionStartPayload(mode: .act, speed: .fastest, display: display.descriptor,
                                                                  pttEnabled: false, capabilities: Capability.core))
        for _ in 0..<100 where session.states.isEmpty { try? await Task.sleep(nanoseconds: 50_000_000) }
        check(session.states.first?.state == .listening,
              "session.start with capabilities \(Capability.core) accepted (state.changed → \(session.states.first.map { "\($0.state.rawValue)/\($0.reason ?? "-")" } ?? "none"))")

        client.send(MessageType.userTextInput, UserTextInputPayload(text: "v1.1 integration check: inspect the middle, wait, then finish."))
        let turnDeadline = Date().addingTimeInterval(45)
        while Date() < turnDeadline {
            if session.closedCode != nil { break }
            if llm.requests.count >= 3, session.states.last?.state == .listening, session.states.count > 2 { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        // Turn 2: reactive_reflex (dry run).
        let turnOneRounds = llm.requests.count
        try? await Task.sleep(nanoseconds: 300_000_000)
        client.send(MessageType.userTextInput, UserTextInputPayload(text: "v1.1 integration check: watch for the magenta target with a reflex, then finish."))
        let reactiveDeadline = Date().addingTimeInterval(45)
        while Date() < reactiveDeadline {
            if session.closedCode != nil { break }
            if llm.requests.count >= turnOneRounds + 2, session.states.last?.state == .listening, session.reactiveEnded != nil { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        // Turn 3: v1.3 introspection (read-only).
        let turnTwoRounds = llm.requests.count
        try? await Task.sleep(nanoseconds: 300_000_000)
        client.send(MessageType.userTextInput, UserTextInputPayload(text: "v1.3 integration check: list window commands, read the screen text, inspect the UI, then finish."))
        let introspectDeadline = Date().addingTimeInterval(45)
        while Date() < introspectDeadline {
            if session.closedCode != nil { break }
            if llm.requests.count >= turnTwoRounds + 4, session.states.last?.state == .listening, session.outcomes.count >= 3 { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        try? await Task.sleep(nanoseconds: 500_000_000)
        client.send(MessageType.sessionStop, SessionReasonPayload(reason: "integration_done"))
        try? await Task.sleep(nanoseconds: 400_000_000)
        FlightRecorder.app.flush()
        try? await Task.sleep(nanoseconds: 300_000_000)

        // 4. Verdicts: app view.
        check(session.closedCode == nil, "WebSocket never closed by the daemon (1007 = validation error)\(session.closedCode.map { ": closed \($0)" } ?? "")")
        let requests = session.frameRequests
        let full = requests.first { $0.roi == nil }
        let roi = requests.first { $0.roi != nil }
        check(full != nil, "daemon requested a full frame (reason \(full?.reason ?? "-"))")
        check(roi?.roi == [250, 250, 750, 750] && roi?.includeAx == false && roi?.requestId != nil && roi?.basisFrameId != nil,
              "daemon requested ROI [250,250,750,750] include_ax:false with request_id + basis_frame_id (got \(roi.map { "\($0.roi ?? []) include_ax=\(String(describing: $0.includeAx)) request_id=\($0.requestId != nil) basis=\($0.basisFrameId != nil)" } ?? "none"))")
        let execute = session.executes.first
        check(execute?.captureAfter?.observationId != nil,
              "action.execute carried capture_after \(execute?.captureAfter.map { "max_edge=\($0.maxEdge ?? -1) q=\($0.quality ?? -1) include_ax=\(String(describing: $0.includeAx)) settle_ms_max=\($0.settleMsMax ?? -1)" } ?? "none")")

        // Ordering from the app's own flight log: action.result send precedes the post_action frame.
        let appLog = FlightRecorder.app.currentFileURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        let events = appLog.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        let resultSeq = events.first { ($0["event"] as? String) == "send" && (($0["data"] as? [String: Any])?["type"] as? String) == MessageType.actionResult }?["seq"] as? Int
        let pushed = events.first { ($0["event"] as? String) == "frame.sent" && (($0["data"] as? [String: Any])?["trigger"] as? String) == "post_action" }
        let pushedData = pushed?["data"] as? [String: Any]
        check(resultSeq != nil && (pushed?["seq"] as? Int).map { $0 > resultSeq! } == true,
              "action.result sent before the post_action frame (seq \(resultSeq ?? -1) < \(pushed?["seq"] as? Int ?? -1)); settle_ms=\(pushedData?["settle_ms"] ?? "-") settled=\(pushedData?["settled"] ?? "-")")
        let sentFrames = events.filter { ($0["event"] as? String) == "frame.sent" }.compactMap { $0["data"] as? [String: Any] }
        note("app frames sent: " + sentFrames.map { "\($0["trigger"] ?? "?")(bytes=\($0["bytes"] ?? "?"), compose=\($0["compose_ms"] ?? "?")ms, ax=\($0["ax_elements"] ?? "?"), wait=\($0["wait_ms"] ?? "?")ms)" }.joined(separator: ", "))

        // 5. Verdicts: daemon view (its own flight recorder + stderr).
        let daemonRows = daemonEvents(in: daemonLogs)
        let received = daemonRows.filter { ($0["event"] as? String) == "frame.received" }
        let reasons = received.compactMap { $0["reason"] as? String }
        note("daemon frame.received reasons: \(reasons)")
        check(received.contains { ($0["reason"] as? String) == "roi" }, "daemon accepted the ROI frame (roi + observation_id + basis_frame_id correlated)")
        let post = received.first { ($0["reason"] as? String) == "post_action" }
        check(post != nil && (post?["fallback"] as? Bool) == false && post?["batch_id"] != nil && post?["settled"] != nil && post?["timing"] != nil,
              "daemon accepted the PUSHED post_action frame without fallback: settle_ms=\(post?["settle_ms"] ?? "-") settled=\(post?["settled"] ?? "-") timing=\(post?["timing"].map { "\($0)" }?.replacingOccurrences(of: "\n", with: " ") ?? "-")")
        let bad = daemonRows.filter { row in
            let e = row["event"] as? String ?? ""
            return e == "ipc.error" || e == "frame.timeout" || e == "tool.invalid_arguments" || e == "action.timeout"
        }
        check(bad.isEmpty, "daemon recorded no ipc.error / frame.timeout / invalid tool args (\(bad.map { $0["event"] as? String ?? "?" }))")
        let stderrIssues = output.stderrLines().filter { $0.contains("Traceback") || $0.contains("1007") || $0.contains("ValidationError") || $0.contains(" ERROR ") }
        check(stderrIssues.isEmpty, "daemon stderr has no tracebacks/validation errors\(stderrIssues.isEmpty ? "" : ": \(stderrIssues.prefix(3))")")
        check(llm.requests.count >= 3, "daemon ran \(llm.requests.count) LLM rounds against the stand-in (inspect_region → wait → task_complete)")
        let images = llm.requests.map(\.images)
        check(images.count >= 3 && images[1] >= 1 && images[2] >= 1,
              "ROI crop and pushed post-action frame reached the LLM request (images per round \(images))")
        // 6. reactive_reflex: start → engine (dry run) → ended → reactive_end verification frame.
        let start = session.reactiveStarts.first
        check(start != nil && start?.mode == .colorBlob && start?.basisFrameId != nil && start?.displayId == display.id
              && start?.roi == [0, 0, 1000, 1000] && start?.maxActions == 3,
              "daemon sent reactive.start (mode=\(start?.mode.rawValue ?? "-") basis=\(start?.basisFrameId != nil) display=\(start?.displayId.map(String.init) ?? "-") max_actions=\(start?.maxActions ?? -1))")
        check(session.reactiveRejected == nil, "app accepted reactive.start (ReactiveLimits)\(session.reactiveRejected.map { ": rejected \($0)" } ?? "")")
        let ended = session.reactiveEnded
        check(ended != nil && ended?.reactiveId == start?.reactiveId && ended?.reason != .error,
              "app sent reactive.ended reason=\(ended?.reason.rawValue ?? "-") actions=\(ended?.actions ?? -1) elapsed=\(ended?.elapsedMs ?? -1)ms stale=\(ended?.staleRejected ?? -1) (dry run: \(session.dryRunCGEvents) CGEvents posted)")
        check(session.dryRunCGEvents == 0 && executor.lastInputNs == inputBaselineNs, "dry run posted zero CGEvents (executor lastInputNs unchanged)")
        let endFrame = sentFrames.first { ($0["trigger"] as? String) == "reactive_end" }
        check(endFrame != nil, "app sent the reactive_end verification frame (bytes=\(endFrame?["bytes"] ?? "-"), compose=\(endFrame?["compose_ms"] ?? "-")ms)")
        let daemonEnded = daemonRows.first { ($0["event"] as? String) == "reactive.ended" }
        check((daemonEnded?["matched"] as? Bool) == true, "daemon matched reactive.ended to its run (reason=\(daemonEnded?["reason"] ?? "-"))")
        check(reasons.contains("reactive_end"), "daemon accepted the reactive_end verification frame (frame.received reason=reactive_end)")
        check(daemonRows.contains { ($0["event"] as? String) == "reactive.start" }, "daemon recorded reactive.start")
        check(llm.requests.count >= turnOneRounds + 2 && (llm.requests.last?.images ?? 0) >= 1,
              "reactive tool result + verification frame reached the next LLM round (rounds \(llm.requests.count), images \(llm.requests.map(\.images)))")
        // 7. v1.3: introspection answered on the isolated worker, accepted by the daemon, outcome per turn.
        let kinds: [IntrospectRequestPayload.Kind] = [.menuBar, .visualOcr, .axSubtree]
        for kind in kinds {
            let request = session.introspectRequests.first { $0.kind == kind }
            let result = session.introspectResults.first { $0.kind == kind }
            check(request != nil && result != nil && result?.status != .error && result?.requestId == request?.requestId,
                  "introspect \(kind.rawValue): request → result status=\(result?.status.rawValue ?? "-") complete=\(result?.complete ?? false) items=\(result?.items.count ?? -1) elapsed=\(result?.elapsedMs ?? -1)ms budget=\(Int((request?.budget ?? 0) * 1000))ms app=\(result?.app?.name ?? "-")\(result?.error.map { " error=\($0)" } ?? "")")
            if let result, let request { check(result.elapsedMs <= request.budget * 1000 + 60, "introspect \(kind.rawValue) stayed within its budget (+60 ms slack): \(result.elapsedMs) ms") }
        }
        let toolTexts = llm.requests.suffix(4).map(\.flags)
        check(!toolTexts.contains { $0.contains("timed_out") || $0.contains { $0.hasPrefix("failed") } },
              "daemon fed every inspection result to the model (no 'Inspection timed out/failed'): \(toolTexts)")
        check(session.outcomes.count >= 3 && session.outcomes.allSatisfy { $0.statusValue != nil && !$0.message.isEmpty },
              "turn.outcome for every turn: \(session.outcomes.map { "\($0.status)/\($0.code)" })")
        check(session.outcomes.last.map { TurnEndNotice.make(outcome: $0, ttsEnabled: false)?.text == $0.message } == true,
              "turn.outcome message is what the caption shows (TTS muted): \(session.outcomes.last?.message ?? "-")")
        note("daemon stderr tail: \(output.stderrTail(6))")
        // Frames/AX of the user's screen: never keep them (OPENDIVE_V11_KEEP=1 keeps them for debugging only).
        if ProcessInfo.processInfo.environment["OPENDIVE_V11_KEEP"] != "1" { try? FileManager.default.removeItem(at: work) }
        return failures == 0
    }

    private static func daemonEvents(in root: URL) -> [[String: Any]] {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
        var rows: [[String: Any]] = []
        for case let url as URL in walker where url.pathExtension == "jsonl" {
            for line in ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n") {
                // Daemon rows are {ts, mono_ms, event, turn_id, payload:{…}}: flatten payload fields next to `event`.
                guard let row = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
                var flat = row["payload"] as? [String: Any] ?? [:]
                flat["event"] = row["event"]
                flat["mono_ms"] = row["mono_ms"]
                rows.append(flat)
            }
        }
        return rows
    }
}

/// App-side behaviour of AppModel for the harness: request_frame → FramePipeline, action.execute → executeAndPush.
@MainActor
private final class HarnessSession {
    let display: DisplayInfo
    let capture: ScreenCaptureEngine
    let ax: AXSnapshotter
    let executor: ActionExecutor
    let client: DaemonClient
    var connected = false
    var closedCode: Int?
    var states: [StateChangedPayload] = []
    var frameRequests: [RequestFramePayload] = []
    var executes: [ActionExecutePayload] = []
    var reactiveStarts: [ReactiveStartPayload] = []
    var reactiveEnded: ReactiveEndedPayload?
    var reactiveRejected: String?
    var outcomes: [TurnOutcomePayload] = []
    var introspectRequests: [IntrospectRequestPayload] = []
    var introspectResults: [IntrospectResultPayload] = []
    private lazy var introspection = IntrospectionService(ax: ax)
    /// Stays 0: the engine runs with `dryRun`, so detections never reach the executor.
    var dryRunCGEvents = 0
    private var viewport: CGRect?
    private var mapper: CoordinateMapper?
    private let reactive: ReactiveTargetEngine

    init(display: DisplayInfo, capture: ScreenCaptureEngine, ax: AXSnapshotter, executor: ActionExecutor, client: DaemonClient) {
        self.display = display
        self.capture = capture
        self.ax = ax
        self.executor = executor
        self.client = client
        reactive = ReactiveTargetEngine(capture: capture, executor: executor, ax: ax)
        reactive.onEvent = { event in client.send(MessageType.reactiveEvent, event) }
        reactive.onSyntheticCursor = { [weak self] _ in Task { @MainActor in self?.dryRunCGEvents += 1 } }
        // Same as AppModel: ended first, then the verification frame unless the user took over.
        reactive.onEnded = { [weak self] ended in
            client.send(MessageType.reactiveEnded, ended)
            Task { @MainActor in
                guard let self else { return }
                self.reactiveEnded = ended
                if ended.reason.wantsVerificationFrame { self.dispatch(FrameRequest(trigger: .reactiveEnd, maxEdge: nil, quality: nil)) }
            }
        }
    }

    func connection(_ state: DaemonClient.ConnectionState) {
        if state == .connected { connected = true }
        if state == .disconnected, connected { closedCode = closedCode ?? -1 }
    }

    func route(_ text: String) {
        guard let header = try? EnvelopeCodec.header(of: text) else { return }
        switch header.type {
        case MessageType.stateChanged:
            if let p = try? EnvelopeCodec.payload(StateChangedPayload.self, from: text) { states.append(p) }
        case MessageType.perceptionRequestFrame:
            guard let p = try? EnvelopeCodec.payload(RequestFramePayload.self, from: text) else { return }
            frameRequests.append(p)
            let roi = NormalizedROI(p.roi).flatMap { $0.isFull ? nil : $0 }
            var request = FrameRequest(trigger: roi != nil ? .roi : (p.reason == "post_action" ? .postAction : .onDemand),
                                       maxEdge: p.maxEdge, quality: p.quality)
            request.includeAx = p.includeAx ?? true
            request.observationId = p.requestId
            request.roi = roi
            request.basisFrameId = p.basisFrameId
            dispatch(request)
        case MessageType.reactiveStart:
            guard let p = try? EnvelopeCodec.payload(ReactiveStartPayload.self, from: text) else { return }
            reactiveStarts.append(p)
            startReactive(p)
        case MessageType.reactiveCancel:
            let p = try? EnvelopeCodec.payload(ReactiveCancelPayload.self, from: text)
            reactive.cancel(reactiveId: p?.reactiveId)
        case MessageType.turnOutcome:
            if let p = try? EnvelopeCodec.payload(TurnOutcomePayload.self, from: text) { outcomes.append(p) }
        case MessageType.introspectRequest:
            guard let p = try? EnvelopeCodec.payload(IntrospectRequestPayload.self, from: text) else { return }
            introspectRequests.append(p)
            let client = self.client
            introspection.handle(p) { result in
                client.send(MessageType.introspectResult, result)
                Task { @MainActor in self.introspectResults.append(result) }
            }
        case MessageType.actionExecute:
            guard let p = try? EnvelopeCodec.payload(ActionExecutePayload.self, from: text) else { return }
            executes.append(p)
            let mapper = self.mapper ?? display.mapper
            let executor = self.executor, capture = self.capture, client = self.client
            Task.detached(priority: .high) {
                await FramePipeline.executeAndPush(p, mode: .act, mapper: mapper, hooks: ExecutorHooks(), executor: executor,
                                                   capture: capture, client: client, followDisplay: { false },
                                                   dispatch: { request in await MainActor.run { self.dispatch(request) } })
            }
        default:
            break
        }
    }

    /// AppModel.startReactive without the tap arming, and with `dryRun` forced on.
    private func startReactive(_ start: ReactiveStartPayload) {
        func reject(_ reason: ReactiveEndReason, _ error: String) {
            reactiveRejected = "\(reason.rawValue): \(error)"
            client.send(MessageType.reactiveEnded, ReactiveEndedPayload(
                reactiveId: start.reactiveId, reason: reason, actions: 0, misses: 0, staleRejected: 0, elapsedMs: 0, clicksPerMin: 0,
                reactionMeanMs: nil, reactionP50Ms: nil, reactionP95Ms: nil, error: error))
        }
        let limits: ReactiveLimits
        switch ReactiveLimits.validate(start, mode: .act) {
        case .success(let l): limits = l
        case .failure(let rejection): return reject(rejection.reason, rejection.message ?? "invalid")
        }
        guard let viewport else { return reject(.error, "no frame has been sent yet") }
        var context = ReactiveTargetEngine.Context(start: start, limits: limits, viewport: viewport, displayID: display.id,
                                                   blocklist: SensitiveAppBlocklist(), maskSecureFields: true,
                                                   secureRects: ax.recentSecureRects(maxAge: 5) ?? [])
        context.dryRun = true
        reactive.start(context)
    }

    /// Same job resolution as AppModel.dispatchFrame (viewport, ROI, coverage, defaults).
    private func dispatch(_ request: FrameRequest) {
        let front = DisplayCatalog.frontmostWindow()
        let viewport = request.roi != nil && self.viewport != nil
            ? self.viewport!
            : CaptureViewport.region(display: display.quartzBounds, anchor: front?.bounds, attached: front?.attached ?? [], previous: self.viewport,
                                     framing: .tight)
        let captureRegion = request.roi?.globalRect(in: viewport) ?? viewport
        let mapper = CoordinateMapper(displayBounds: viewport, surfaceBounds: display.quartzBounds)
        let job = FrameJob(request: request, display: display, viewport: viewport, captureRegion: captureRegion, mapper: mapper,
                           imageMapper: CoordinateMapper(displayBounds: captureRegion, surfaceBounds: display.quartzBounds),
                           coverageTarget: viewport.size == display.quartzBounds.size ? nil : viewport,
                           edge: request.maxEdge ?? 1024, quality: request.quality ?? 65, blocklist: SensitiveAppBlocklist(),
                           maskSecure: true, legacySettle: 0.3, lastInputNs: executor.lastInputNs, restartedNs: 0,
                           frameRequestId: request.observationId ?? String(UUID().uuidString.prefix(8)))
        let capture = self.capture, ax = self.ax, client = self.client, introspection = self.introspection
        Task.detached(priority: .high) {
            await FramePipeline.produce(job, capture: capture, ax: ax, client: client, onSent: { introspection.noteFrame($0) }) { _ in
                if request.roi == nil {
                    await MainActor.run {
                        self.viewport = viewport
                        self.mapper = mapper
                    }
                }
            }
        }
    }
}

/// Thread-safe stdout/stderr line collector for the daemon process.
private final class LineCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var outBuffer = Data()
    private var outLines: [String] = []
    private var errBuffer = Data()
    private var errLines: [String] = []

    func append(stdout data: Data) { lock.withLock { split(&outBuffer, data, into: &outLines) } }
    func append(stderr data: Data) { lock.withLock { split(&errBuffer, data, into: &errLines) } }

    private func split(_ buffer: inout Data, _ data: Data, into lines: inout [String]) {
        buffer.append(data)
        while let nl = buffer.firstIndex(of: 0x0A) {
            lines.append(String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self))
            buffer.removeSubrange(buffer.startIndex...nl)
        }
    }

    func takeStdoutLines() -> [String] { lock.withLock { defer { outLines.removeAll() }; return outLines } }
    func stderrLines() -> [String] { lock.withLock { errLines } }
    func stderrTail(_ n: Int) -> String { lock.withLock { errLines.suffix(n).joined(separator: " | ") } }
}

/// Minimal HTTP/1.1 OpenRouter stand-in: streams scripted tool calls as SSE (`/chat/completions`), 200 for anything else.
final class FakeOpenRouter: @unchecked Sendable {
    struct Recorded: Sendable {
        let path: String
        let bytes: Int
        let images: Int
        /// Inspection outcomes visible in the tool results the daemon sent ("items", "timed_out", "failed").
        let flags: [String]
    }

    private let script: [(name: String, arguments: String)]
    private let queue = DispatchQueue(label: "com.opendive.v11.fakellm")
    private let lock = NSLock()
    private var listener: NWListener?
    private var recorded: [Recorded] = []

    init(script: [(String, String)]) { self.script = script.map { (name: $0.0, arguments: $0.1) } }

    var requests: [Recorded] { lock.withLock { recorded } }

    func start() async -> UInt16? {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        guard let listener = try? NWListener(using: parameters, on: .any) else { return nil }
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.read(connection, buffer: Data())
        }
        return await withCheckedContinuation { (continuation: CheckedContinuation<UInt16?, Never>) in
            let once = OSAllocatedUnfairLock(initialState: false)
            listener.stateUpdateHandler = { state in
                let port: UInt16?
                switch state {
                case .ready: port = listener.port?.rawValue
                case .failed, .cancelled: port = nil
                default: return
                }
                if once.withLock({ done in defer { done = true }; return !done }) { continuation.resume(returning: port) }
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener?.cancel() }

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, complete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            while let request = Self.parse(&buffer) { self.respond(to: request, on: connection) }
            if complete || error != nil {
                connection.cancel()
                return
            }
            self.read(connection, buffer: buffer)
        }
    }

    private struct Request { let method: String; let path: String; let body: Data }

    private static func parse(_ buffer: inout Data) -> Request? {
        guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buffer[buffer.startIndex..<headerEnd.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        let length = lines.compactMap { line -> Int? in
            let kv = line.split(separator: ":", maxSplits: 1)
            return kv.count == 2 && kv[0].lowercased() == "content-length" ? Int(kv[1].trimmingCharacters(in: .whitespaces)) : nil
        }.first ?? 0
        let bodyStart = headerEnd.upperBound
        guard buffer.distance(from: bodyStart, to: buffer.endIndex) >= length else { return nil }
        let bodyEnd = buffer.index(bodyStart, offsetBy: length)
        let body = buffer.subdata(in: bodyStart..<bodyEnd)
        buffer.removeSubrange(buffer.startIndex..<bodyEnd)
        return Request(method: parts.count > 0 ? String(parts[0]) : "", path: parts.count > 1 ? String(parts[1]) : "", body: body)
    }

    private func respond(to request: Request, on connection: NWConnection) {
        guard request.method == "POST", request.path.hasSuffix("/chat/completions") else {
            // HEAD (httpx preconnect) must carry no body, or the kept-alive connection desyncs.
            send(connection, status: "200 OK", type: "application/json", body: Data(#"{"data":{}}"#.utf8), headOnly: request.method == "HEAD")
            return
        }
        let text = String(decoding: request.body, as: UTF8.self)
        let images = text.components(separatedBy: "data:image/").count - 1
        let index: Int = lock.withLock {
            var flags: [String] = []
            if text.contains("Inspection timed out") { flags.append("timed_out") }
            if text.contains("Inspection failed") { flags.append("failed") }
            for (marker, flag) in [("Inspection window changed", "failed:window_changed"), ("Frame changed. Observe again", "failed:frame_changed"),
                                   ("Inspect a current frame", "failed:no_frame"), ("App is redacted", "failed:redacted")]
            where text.contains(marker) { flags.append(flag) }
            if text.contains("\\\"items\\\"") { flags.append("items") }
            recorded.append(Recorded(path: request.path, bytes: request.body.count, images: images, flags: flags))
            return recorded.count - 1
        }
        let step = script[min(index, script.count - 1)]
        func json(_ object: Any) -> String {
            String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), as: UTF8.self)
        }
        let call: [String: Any] = ["index": 0, "id": "call_\(index)", "type": "function",
                                   "function": ["name": step.name, "arguments": step.arguments]]
        let first: [String: Any] = ["id": "gen-\(index)", "provider": "integration", "model": "integration",
                                    "choices": [["index": 0, "delta": ["role": "assistant", "tool_calls": [call]], "finish_reason": NSNull()]]]
        let last: [String: Any] = ["id": "gen-\(index)", "choices": [["index": 0, "delta": [String: Any](), "finish_reason": "tool_calls"]],
                                   "usage": ["prompt_tokens": 100, "completion_tokens": 10, "cost": 0.0]]
        let sse = "data: \(json(first))\n\ndata: \(json(last))\n\ndata: [DONE]\n\n"
        send(connection, status: "200 OK", type: "text/event-stream", body: Data(sse.utf8))
    }

    private func send(_ connection: NWConnection, status: String, type: String, body: Data, headOnly: Bool = false) {
        var response = Data("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: keep-alive\r\n\r\n".utf8)
        if !headOnly { response.append(body) }
        connection.send(content: response, completion: .idempotent)
    }
}
