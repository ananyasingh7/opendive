// ABOUTME: Spawns and supervises `uv run --project <repo>/daemon opendive-daemon --port 0 --token-stdin` (contract §1).
// ABOUTME: Writes the token line to stdin (kept open for EOF supervision), parses OPENDIVE_READY, restarts with backoff, terminates cleanly.

import Foundation
import OpenDiveCore
import os

@MainActor
final class DaemonSupervisor {
    enum Phase: Equatable {
        case stopped
        case launching
        case ready(ReadyInfo)
        case failed(String)
    }

    private let log = Logger(subsystem: "com.opendive.app", category: "daemon")
    private(set) var phase: Phase = .stopped {
        didSet {
            Flight.rec("daemon", "phase", ["phase": .string("\(phase)")])
            onPhaseChange?(phase)
        }
    }
    private(set) var token: String = ""

    var onPhaseChange: ((Phase) -> Void)?
    /// Supplies the API key at launch time (Keychain read happens on demand, never cached here).
    var apiKeyProvider: () -> String? = { nil }
    /// Optional local Hermes gateway key, sent as `Launch.hermes_api_key` over stdin (never via the environment).
    var hermesKeyProvider: () -> String? = { nil }
    /// An offline-flagged launch died before READY: the next attempts go online (first-run downloads, new deps).
    private var offlineLaunchFailed = false
    private var offlineFlagsApplied = false
    var daemonDirectoryOverride: () -> String = { "" }

    private var process: Process?
    private var stdinHandle: FileHandle?
    private var stdoutBuffer = Data()
    private var readyTimeout: DispatchWorkItem?
    private var restartAttempts = 0
    private var intentionalStop = false

    /// First launch may run `uv sync` and resolve MLX wheels, so allow a generous window.
    private let readyTimeoutSeconds: TimeInterval = 240
    private let maxRestartAttempts = 5

    // MARK: Launch

    func start() {
        guard process == nil else { return }
        intentionalStop = false
        launch()
    }

    private func launch() {
        guard let uv = Self.locateUV() else {
            phase = .failed("uv not found. Install uv or set OPENDIVE_UV.")
            return
        }
        guard let daemonDir = Self.locateDaemonDirectory(override: daemonDirectoryOverride()) else {
            phase = .failed("daemon/ project not found. Set OPENDIVE_DAEMON_DIR or choose it in Settings.")
            return
        }
        do {
            token = try Handshake.generateToken()
        } catch {
            phase = .failed("Could not generate session token")
            return
        }

        let proc = Process()
        proc.executableURL = uv
        proc.arguments = Handshake.daemonArguments(daemonDirectory: daemonDir.path)
        proc.currentDirectoryURL = daemonDir
        var env = ProcessInfo.processInfo.environment
        env["PYTHONUNBUFFERED"] = "1"
        env["PATH"] = Self.augmentedPATH(env["PATH"])
        // Never leak the keys via the environment; they travel over stdin only.
        env.removeValue(forKey: "OPENROUTER_API_KEY")
        env.removeValue(forKey: "OPENDIVE_HERMES_API_KEY")
        // Skip uv / Hugging Face network checks only when everything is already on disk (avoids long cold-start hangs).
        let hub = DaemonLaunchEnvironment.hubCacheDirectory(env: env, home: NSHomeDirectory())
        let modelsCached = DaemonLaunchEnvironment.modelsCached(hubDirectory: hub)
        let synced = DaemonLaunchEnvironment.environmentSynced(daemonDirectory: daemonDir.path)
        let flagged = DaemonLaunchEnvironment.apply(to: env, modelsCached: modelsCached, environmentSynced: synced,
                                                    offlineAllowed: !offlineLaunchFailed)
        offlineFlagsApplied = flagged["UV_OFFLINE"] != env["UV_OFFLINE"] || flagged["HF_HUB_OFFLINE"] != env["HF_HUB_OFFLINE"]
        env = flagged
        Flight.rec("daemon", "launch_env", ["models_cached": .bool(modelsCached), "venv_synced": .bool(synced),
                                            "uv_offline": .of(env["UV_OFFLINE"]), "hf_hub_offline": .of(env["HF_HUB_OFFLINE"]),
                                            "offline_retry": .bool(offlineLaunchFailed)])
        proc.environment = env

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        stdoutBuffer.removeAll()
        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            Task { @MainActor in self?.consumeStdout(data) }
        }
        let log = self.log
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                Flight.rec("daemon", "stderr", ["line": .string(String(line))])
                // .info is memory-only in the unified log. INFO and above (turn.*, action.*, barge-in/interrupt reasons,
                // warnings, tracebacks) persist so a live session can be reconstructed; only DEBUG stays volatile.
                // The daemon redacts keys in these lines.
                if !line.contains(" DEBUG ") {
                    log.notice("daemon: \(String(line), privacy: .public)")
                } else {
                    log.info("daemon: \(String(line), privacy: .public)")
                }
            }
        }
        proc.terminationHandler = { [weak self] p in
            let status = p.terminationStatus
            Task { @MainActor in self?.handleTermination(status: status) }
        }

        phase = .launching
        do {
            try proc.run()
        } catch {
            phase = .failed("Failed to launch daemon: \(error.localizedDescription)")
            return
        }
        process = proc
        stdinHandle = stdinPipe.fileHandleForWriting
        log.info("daemon launched pid=\(proc.processIdentifier) dir=\(daemonDir.path, privacy: .public)")
        Flight.rec("daemon", "spawned", ["pid": .of(proc.processIdentifier), "dir": .string(daemonDir.path), "uv": .string(uv.path),
                                         "args": .of(proc.arguments ?? []), "attempt": .of(restartAttempts)])

        let line = Handshake.stdinLine(token: token, openRouterAPIKey: apiKeyProvider(), hermesAPIKey: hermesKeyProvider())
        do {
            try stdinPipe.fileHandleForWriting.write(contentsOf: Data(line.utf8))
        } catch {
            log.error("failed writing handshake to daemon stdin: \(error.localizedDescription, privacy: .public)")
            Flight.rec("daemon", "handshake.write_failed", ["error": .string(error.localizedDescription)])
        }

        let timeout = DispatchWorkItem { [weak self] in
            guard let self, case .launching = self.phase else { return }
            self.log.error("daemon did not print OPENDIVE_READY in time")
            Flight.rec("daemon", "ready.timeout", ["timeout_s": .of(self.readyTimeoutSeconds)])
            self.phase = .failed("Daemon did not become ready")
            self.terminateProcess()
        }
        readyTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + readyTimeoutSeconds, execute: timeout)
    }

    private func consumeStdout(_ data: Data) {
        stdoutBuffer.append(data)
        while let newline = stdoutBuffer.firstIndex(of: 0x0A) {
            let lineData = stdoutBuffer[stdoutBuffer.startIndex..<newline]
            stdoutBuffer.removeSubrange(stdoutBuffer.startIndex...newline)
            let line = String(decoding: lineData, as: UTF8.self)
            do {
                if let info = try Handshake.parseReadyLine(line) {
                    readyTimeout?.cancel()
                    restartAttempts = 0
                    log.info("daemon ready on port \(info.port)")
                    Flight.rec("daemon", "ready", ["host": .string(info.host), "port": .of(info.port),
                                                   "protocol_version": .of(info.protocolVersion)])
                    phase = .ready(info)
                } else if !line.isEmpty {
                    log.debug("daemon stdout: \(line, privacy: .public)")
                    Flight.rec("daemon", "stdout", ["line": .string(line)])
                }
            } catch {
                log.error("bad READY line: \(String(describing: error), privacy: .public)")
                Flight.rec("daemon", "ready.bad_line", ["error": .string(String(describing: error))])
                phase = .failed("Daemon handshake failed")
                terminateProcess()
            }
        }
    }

    private func handleTermination(status: Int32) {
        readyTimeout?.cancel()
        process = nil
        stdinHandle = nil
        log.info("daemon exited status=\(status)")
        Flight.rec("daemon", "exited", ["status": .of(status), "intentional": .bool(intentionalStop), "attempt": .of(restartAttempts)])
        guard !intentionalStop else {
            phase = .stopped
            return
        }
        if case .launching = phase, offlineFlagsApplied, !offlineLaunchFailed {
            // Died before READY with our offline flags: retry online right away (missing cache / new dependencies).
            offlineLaunchFailed = true
            log.notice("daemon exited before READY with offline flags; retrying online")
            Flight.rec("daemon", "offline_launch_failed", ["status": .of(status)])
            launch()
            return
        }
        if case .failed = phase { return }
        guard restartAttempts < maxRestartAttempts else {
            phase = .failed("Daemon keeps exiting (status \(status))")
            return
        }
        restartAttempts += 1
        let delay = min(pow(2.0, Double(restartAttempts - 1)), 16)
        phase = .launching
        log.info("restarting daemon in \(delay)s (attempt \(self.restartAttempts))")
        Flight.rec("daemon", "restart.scheduled", ["delay_s": .of(delay), "attempt": .of(restartAttempts)])
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.intentionalStop, self.process == nil else { return }
            self.launch()
        }
    }

    /// Forces a restart (e.g. heartbeat loss while the process is still alive).
    func restart() {
        guard let process else {
            start()
            return
        }
        log.info("restart requested for pid \(process.processIdentifier)")
        Flight.rec("daemon", "restart.requested", ["pid": .of(process.processIdentifier)])
        terminateProcess()
    }

    // MARK: Shutdown

    /// Clean shutdown: close stdin (daemon exits within 2s on EOF), then SIGTERM, then SIGKILL.
    func stop(waitUpTo seconds: TimeInterval = 2.5) {
        intentionalStop = true
        readyTimeout?.cancel()
        guard let proc = process else {
            phase = .stopped
            return
        }
        try? stdinHandle?.close()
        stdinHandle = nil
        let deadline = Date().addingTimeInterval(seconds)
        while proc.isRunning && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        if proc.isRunning {
            proc.terminate()
            let killDeadline = Date().addingTimeInterval(1)
            while proc.isRunning && Date() < killDeadline { usleep(20_000) }
            if proc.isRunning { kill(proc.processIdentifier, SIGKILL) }
        }
        process = nil
        phase = .stopped
    }

    private func terminateProcess() {
        guard let proc = process else { return }
        try? stdinHandle?.close()
        stdinHandle = nil
        let pid = proc.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            if proc.isRunning { proc.terminate() }
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                if proc.isRunning { kill(pid, SIGKILL) }
            }
        }
    }

    // MARK: Discovery

    static func locateUV() -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        var candidates: [String] = []
        if let explicit = ProcessInfo.processInfo.environment["OPENDIVE_UV"] { candidates.append(explicit) }
        candidates += ["\(home)/.local/bin/uv", "\(home)/.cargo/bin/uv", "/opt/homebrew/bin/uv", "/usr/local/bin/uv"]
        for dir in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
            candidates.append("\(dir)/uv")
        }
        return candidates.first { fm.isExecutableFile(atPath: $0) }.map(URL.init(fileURLWithPath:))
    }

    /// Order: Settings override → OPENDIVE_DAEMON_DIR → walk up from the bundle → walk up from CWD.
    static func locateDaemonDirectory(override: String) -> URL? {
        let fm = FileManager.default
        func isDaemon(_ url: URL) -> Bool {
            fm.fileExists(atPath: url.appendingPathComponent("pyproject.toml").path)
        }
        var explicit: [String] = []
        if !override.isEmpty { explicit.append(override) }
        if let env = ProcessInfo.processInfo.environment["OPENDIVE_DAEMON_DIR"] { explicit.append(env) }
        for path in explicit {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL
            if isDaemon(url) { return url }
        }
        let roots = [Bundle.main.bundleURL, URL(fileURLWithPath: fm.currentDirectoryPath)]
        for root in roots {
            var dir = root
            for _ in 0..<8 {
                let candidate = dir.appendingPathComponent("daemon")
                if isDaemon(candidate) { return candidate.standardizedFileURL }
                let sibling = dir.deletingLastPathComponent().appendingPathComponent("daemon")
                if isDaemon(sibling) { return sibling.standardizedFileURL }
                dir = dir.deletingLastPathComponent()
            }
        }
        return nil
    }

    static func augmentedPATH(_ existing: String?) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extra = ["\(home)/.local/bin", "\(home)/.cargo/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        let current = (existing ?? "").split(separator: ":").map(String.init)
        return (current + extra.filter { !current.contains($0) }).joined(separator: ":")
    }
}
