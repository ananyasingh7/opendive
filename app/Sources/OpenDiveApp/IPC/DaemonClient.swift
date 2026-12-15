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
            task.resume()
            receiveLoop(task)
        }
    }

    func disconnect() {
        queue.sync { teardownLocked() }
    }

    private func teardownLocked() {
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
        queue.async { [self] in
            guard let task, state == .connected || type == MessageType.ping else { return }
            task.send(.string(text)) { [weak self] error in
                if let error { self?.log.error("send \(type, privacy: .public) failed: \(error.localizedDescription, privacy: .public)") }
            }
        }
    }

    /// Sends a binary frame with the next per-channel sequence number.
    func sendBinary(channel: BinaryChannel, flags: BinaryFrameFlags = [], body: Data) {
        let frame = BinaryFrame(channel: channel, flags: flags, sequence: sequencer.next(channel), body: body)
        let data = frame.encoded()
        queue.async { [self] in
            guard let task, state == .connected else { return }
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
            if let header = try? EnvelopeCodec.header(of: text), header.type == MessageType.pong {
                lastPong = Date()
                return
            }
            onText?(text)
        case .data(let data):
            do {
                onBinary?(try BinaryFrame.decode(data))
            } catch {
                log.error("bad binary frame: \(String(describing: error), privacy: .public)")
            }
        @unknown default:
            break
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
            state = .connected
            startHeartbeatLocked()
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        queue.async { [self] in
            guard webSocketTask === task else { return }
            log.info("websocket closed code=\(closeCode.rawValue)")
            teardownLocked()
        }
    }
}
