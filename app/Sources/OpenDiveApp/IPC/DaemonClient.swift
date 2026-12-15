// ABOUTME: Authenticated loopback WebSocket client (contract §1.4, §2, §3) with 2 s ping heartbeat.
// ABOUTME: Thread-safe send API; text frames are routed to the coordinator, TTS binary frames go straight to audio.

import Foundation
import OpenDiveCore
import os

final class DaemonClient: NSObject, @unchecked Sendable {
    enum ConnectionState: Equatable {
        case disconnected
        case connecting
        case connected
    }

    static let heartbeatInterval: TimeInterval = 2
    static let heartbeatTimeout: TimeInterval = 8

    private let log = Logger(subsystem: "com.opendive.app", category: "ipc")
    private let queue = DispatchQueue(label: "com.opendive.ipc", qos: .userInteractive)
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var heartbeat: DispatchSourceTimer?
    private var lastPong = Date()
    private let sequencer = ChannelSequencer()
    /// Flight-recorder chunk counters per "direction.channel" (IPC queue).
    private var binaryCounts: [String: (count: Int, bytes: Int)] = [:]

    /// Called on the IPC queue.
    var onText: ((String) -> Void)?
    /// Called on the IPC queue (latency-sensitive: TTS audio).
    var onBinary: ((BinaryFrame) -> Void)?
    /// Called on the main queue.
    var onConnectionChange: ((ConnectionState) -> Void)?
    /// Called on the main queue when no pong arrives within the timeout.
    var onHeartbeatLost: (() -> Void)?

    private(set) var state: ConnectionState = .disconnected {
        didSet {
            let s = state
            DispatchQueue.main.async { [weak self] in self?.onConnectionChange?(s) }
        }
    }

    var isConnected: Bool { queue.sync { state == .connected } }

    // MARK: Connect / disconnect

    func connect(info: ReadyInfo, token: String) {
        queue.async { [self] in
            teardownLocked()
            let config = URLSessionConfiguration.ephemeral
            config.connectionProxyDictionary = [:] // loopback must never go through a proxy
            config.httpCookieStorage = nil
            config.urlCache = nil
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            let task = session.webSocketTask(with: Handshake.webSocketRequest(for: info, token: token))
            task.maximumMessageSize = 32 * 1024 * 1024
            self.session = session
            self.task = task
            state = .connecting
            sequencer.reset()
            binaryCounts = [:]
            Flight.rec("ipc", "ws.connecting", ["host": .of(info.host), "port": .of(info.port), "protocol_version": .of(info.protocolVersion)])
            task.resume()
            receiveLoop(task)
        }
    }

    func disconnect() {
        queue.sync { teardownLocked() }
    }

    private func teardownLocked() {
        if task != nil { Flight.rec("ipc", "ws.teardown", ["state": .string("\(state)")]) }
        heartbeat?.cancel()
        heartbeat = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        session?.invalidateAndCancel()
        session = nil
        if state != .disconnected { state = .disconnected }
    }

    // MARK: Send

    func send<P: Codable>(_ type: String, _ payload: P) {
        let text: String
        do {
            text = try EnvelopeCodec.encode(type: type, payload: payload)
        } catch {
            log.error("encode \(type, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        let logged = Flight.isOn && Self.isLogged(type)
        queue.async { [self] in
            guard let task, state == .connected || type == MessageType.ping else {
                if logged { Flight.rec("ipc", "send.dropped", ["type": .string(type), "state": .string("\(state)")]) }
                return
            }
            if logged { Flight.rec("ipc", "send", ["type": .string(type), "envelope": Self.envelopeValue(text)]) }
            task.send(.string(text)) { [weak self] error in
                if let error {
                    self?.log.error("send \(type, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                    Flight.rec("ipc", "send.failed", ["type": .string(type), "error": .string(error.localizedDescription)])
                }
            }
        }
    }

    /// Sends a binary frame with the next per-channel sequence number.
    func sendBinary(channel: BinaryChannel, flags: BinaryFrameFlags = [], body: Data) {
        let frame = BinaryFrame(channel: channel, flags: flags, sequence: sequencer.next(channel), body: body)
        let data = frame.encoded()
        queue.async { [self] in
            guard let task, state == .connected else { return }
            countBinaryLocked(direction: "sent", channel: frame.channel, bytes: data.count)
            task.send(.data(data)) { [weak self] error in
                if let error { self?.log.error("binary send failed: \(error.localizedDescription, privacy: .public)") }
            }
        }
    }

    /// Sends a screen frame (0x03) immediately followed by its paired `perception.frame_meta` (contract §3.2).
    func sendScreenFrame(imageBytes: Data, meta: FrameMetaPayload) {
        do {
            let body = try ScreenFrameBody(frameId: meta.frameId, imageBytes: imageBytes).encoded()
            sendBinary(channel: .screenFrame, body: body)
            send(MessageType.perceptionFrameMeta, meta)
        } catch {
            log.error("screen frame encode failed: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: Receive

    private func receiveLoop(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard task === self.task else { return }
                switch result {
                case .failure(let error):
                    self.log.error("receive failed: \(error.localizedDescription, privacy: .public)")
                    Flight.rec("ipc", "receive.failed", ["error": .string(error.localizedDescription)])
                    self.teardownLocked()
                case .success(let message):
                    self.handle(message)
                    self.receiveLoop(task)
                }
            }
        }
    }

    private func handle(_ message: URLSessionWebSocketTask.Message) {
        switch message {
        case .string(let text):
            let header = try? EnvelopeCodec.header(of: text)
            if header?.type == MessageType.pong {
                lastPong = Date()
                return
            }
            if Flight.isOn, Self.isLogged(header?.type ?? "") {
                Flight.rec("ipc", "recv", ["type": .of(header?.type), "envelope": Self.envelopeValue(text)])
            }
            onText?(text)
        case .data(let data):
            do {
                let frame = try BinaryFrame.decode(data)
                countBinaryLocked(direction: "received", channel: frame.channel, bytes: data.count)
                onBinary?(frame)
            } catch {
                log.error("bad binary frame: \(String(describing: error), privacy: .public)")
                Flight.rec("ipc", "recv.bad_binary", ["bytes": .of(data.count), "error": .string(String(describing: error))])
            }
        @unknown default:
            break
        }
    }

    // MARK: Flight recorder

    /// ping/pong and the ~30 Hz `audio.level` stream are not recorded.
    static func isLogged(_ type: String) -> Bool {
        type != MessageType.ping && type != MessageType.pong && type != MessageType.audioLevel
    }

    /// The envelope as JSON (the recorder redacts `openrouter_api_key`/`token` before writing).
    static func envelopeValue(_ text: String) -> JSONValue {
        (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))) ?? .string(String(text.prefix(4000)))
    }

    /// Mic (0x01) and TTS (0x02) chunks are counted, with a milestone line on the first and every 250th; every screen
    /// frame (0x03) is recorded.
    private func countBinaryLocked(direction: String, channel: BinaryChannel, bytes: Int) {
        guard Flight.isOn else { return }
        let key = "\(direction).\(channel)"
        var entry = binaryCounts[key] ?? (0, 0)
        entry.count += 1
        entry.bytes += bytes
        binaryCounts[key] = entry
        if channel == .screenFrame || entry.count == 1 || entry.count % 250 == 0 {
            Flight.rec("ipc", "binary.\(direction)", ["channel": .string("\(channel)"), "bytes": .of(bytes),
                                                       "count": .of(entry.count), "total_bytes": .of(entry.bytes)])
        }
    }

    // MARK: Heartbeat

    private func startHeartbeatLocked() {
        heartbeat?.cancel()
        lastPong = Date()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.heartbeatInterval, repeating: Self.heartbeatInterval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if Date().timeIntervalSince(self.lastPong) > Self.heartbeatTimeout {
                self.log.error("heartbeat lost")
                Flight.rec("ipc", "heartbeat.lost", ["since_pong_s": .of(Date().timeIntervalSince(self.lastPong))])
                self.teardownLocked()
                DispatchQueue.main.async { self.onHeartbeatLost?() }
                return
            }
            self.send(MessageType.ping, EmptyPayload())
        }
        heartbeat = timer
        timer.resume()
    }
}

extension DaemonClient: URLSessionWebSocketDelegate {
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        queue.async { [self] in
            guard webSocketTask === task else { return }
            log.info("websocket connected")
            Flight.rec("ipc", "ws.connected", ["protocol": .of(`protocol`)])
            state = .connected
            startHeartbeatLocked()
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        queue.async { [self] in
            guard webSocketTask === task else { return }
            log.info("websocket closed code=\(closeCode.rawValue)")
            Flight.rec("ipc", "ws.closed", ["code": .of(closeCode.rawValue),
                                            "reason": .of(reason.flatMap { String(data: $0, encoding: .utf8) })])
            teardownLocked()
        }
    }
}
