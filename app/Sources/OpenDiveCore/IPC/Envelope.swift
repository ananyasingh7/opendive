// ABOUTME: JSON text-frame envelope `{type,id,ts,payload}` per docs/IPC_CONTRACT.md §3.1.
// ABOUTME: Provides typed encoding and two-phase decoding (peek type, then decode payload).

import Foundation

public enum MessageType {
    // Heartbeat
    public static let ping = "ping"
    public static let pong = "pong"

    // App → Daemon
    public static let sessionStart = "session.start"
    public static let sessionStop = "session.stop"
    public static let sessionPause = "session.pause"
    public static let sessionResume = "session.resume"
    public static let sessionConfigUpdate = "session.config_update"
    public static let userTextInput = "user.text_input"
    public static let userOverride = "user.override"
    public static let audioInterrupt = "audio.interrupt"
    public static let userConfirmationResponse = "user.confirmation_response"
    public static let perceptionFrameMeta = "perception.frame_meta"
    public static let actionResult = "action.result"
    public static let modelsStatusRequest = "models.status_request"
    public static let modelsDownloadRequest = "models.download_request"
    public static let reactiveEvent = "reactive.event"
    public static let reactiveEnded = "reactive.ended"

    // Daemon → App
    public static let stateChanged = "state.changed"
    public static let perceptionRequestFrame = "perception.request_frame"
    public static let audioLevel = "audio.level"
    public static let audioStopPlayback = "audio.stop_playback"
    public static let audioSTTTranscript = "audio.stt_transcript"
    public static let transcriptAppend = "transcript.append"
    public static let transcriptDelta = "transcript.delta"
    public static let actionExecute = "action.execute"
    public static let actionCancelBatch = "action.cancel_batch"
    public static let overlayCommand = "overlay.command"
    public static let safetyPrompt = "safety.prompt"
    public static let modelsStatus = "models.status"
    public static let reactiveStart = "reactive.start"
    public static let reactiveCancel = "reactive.cancel"
}

/// Strongly typed envelope.
public struct Envelope<Payload: Codable>: Codable {
    public var type: String
    public var id: String
    public var ts: Int64
    public var payload: Payload

    public init(type: String, id: String = UUID().uuidString.lowercased(), ts: Int64 = Envelope.nowMillis(), payload: Payload) {
        self.type = type
        self.id = id
        self.ts = ts
        self.payload = payload
    }

    public static func nowMillis() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded())
    }
}

/// Empty `{}` payload used by ping/pong and models requests.
public struct EmptyPayload: Codable, Equatable, Sendable {
    public init() {}
}

/// Header-only view used to route an incoming text frame before decoding its payload.
public struct EnvelopeHeader: Decodable, Equatable {
    public var type: String
    public var id: String
    public var ts: Int64
}

public enum EnvelopeCodec {
    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    private static let decoder = JSONDecoder()

    public static func encode<P: Codable>(type: String, payload: P, id: String = UUID().uuidString.lowercased()) throws -> String {
        let envelope = Envelope(type: type, id: id, payload: payload)
        let data = try encoder.encode(envelope)
        return String(decoding: data, as: UTF8.self)
    }

    public static func header(of text: String) throws -> EnvelopeHeader {
        try decoder.decode(EnvelopeHeader.self, from: Data(text.utf8))
    }

    public static func payload<P: Codable>(_ type: P.Type, from text: String) throws -> P {
        try decoder.decode(Envelope<P>.self, from: Data(text.utf8)).payload
    }
}
