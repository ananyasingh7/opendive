// ABOUTME: Binary WebSocket frame codec per docs/IPC_CONTRACT.md §3.2.
// ABOUTME: 4-byte header [channel u8][flags u8][seq u16 BE] followed by the channel body.

import Foundation

/// Binary channel identifiers (contract §3.2).
public enum BinaryChannel: UInt8, Sendable, CaseIterable {
    /// 16 kHz, 16-bit signed LE PCM mono. App → Daemon.
    case micPCM = 0x01
    /// 24 kHz, 32-bit float LE PCM mono. Daemon → App.
    case ttsPCM = 0x02
    /// `[frame_id_len u8][frame_id utf8][image bytes]`. App → Daemon.
    case screenFrame = 0x03
}

/// Header flag bits (contract §3.2).
public struct BinaryFrameFlags: OptionSet, Sendable, Equatable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// Bit 0: end-of-utterance (mic) / end-of-TTS-chunk (tts).
    public static let endOfSegment = BinaryFrameFlags(rawValue: 0x01)
}

public enum BinaryFrameError: Error, Equatable {
    case tooShort(Int)
    case unknownChannel(UInt8)
    case frameIdTooLong(Int)
    case frameIdEmpty
    case malformedScreenBody
}

public struct BinaryFrame: Equatable, Sendable {
    public static let headerLength = 4

    public var channel: BinaryChannel
    public var flags: BinaryFrameFlags
    public var sequence: UInt16
    public var body: Data

    public init(channel: BinaryChannel, flags: BinaryFrameFlags = [], sequence: UInt16, body: Data) {
        self.channel = channel
        self.flags = flags
        self.sequence = sequence
        self.body = body
    }

    /// Serializes header (big-endian seq) + body.
    public func encoded() -> Data {
        var out = Data(capacity: Self.headerLength + body.count)
        out.append(channel.rawValue)
        out.append(flags.rawValue)
        out.append(UInt8(truncatingIfNeeded: sequence >> 8))
        out.append(UInt8(truncatingIfNeeded: sequence & 0xFF))
        out.append(body)
        return out
    }

    public static func decode(_ data: Data) throws -> BinaryFrame {
        guard data.count >= headerLength else { throw BinaryFrameError.tooShort(data.count) }
        let bytes = [UInt8](data.prefix(headerLength))
        guard let channel = BinaryChannel(rawValue: bytes[0]) else {
            throw BinaryFrameError.unknownChannel(bytes[0])
        }
        let sequence = (UInt16(bytes[2]) << 8) | UInt16(bytes[3])
        let body = Data(data.dropFirst(headerLength))
        return BinaryFrame(channel: channel, flags: BinaryFrameFlags(rawValue: bytes[1]), sequence: sequence, body: body)
    }
}

/// Body layout for channel 0x03.
public struct ScreenFrameBody: Equatable, Sendable {
    public var frameId: String
    public var imageBytes: Data

    public init(frameId: String, imageBytes: Data) {
        self.frameId = frameId
        self.imageBytes = imageBytes
    }

    public func encoded() throws -> Data {
        let idBytes = Data(frameId.utf8)
        guard !idBytes.isEmpty else { throw BinaryFrameError.frameIdEmpty }
        guard idBytes.count <= Int(UInt8.max) else { throw BinaryFrameError.frameIdTooLong(idBytes.count) }
        var out = Data(capacity: 1 + idBytes.count + imageBytes.count)
        out.append(UInt8(idBytes.count))
        out.append(idBytes)
        out.append(imageBytes)
        return out
    }

    public static func decode(_ body: Data) throws -> ScreenFrameBody {
        let bytes = [UInt8](body)
        guard let idLength = bytes.first.map(Int.init), idLength > 0, bytes.count >= 1 + idLength else {
            throw BinaryFrameError.malformedScreenBody
        }
        guard let frameId = String(bytes: bytes[1..<(1 + idLength)], encoding: .utf8) else {
            throw BinaryFrameError.malformedScreenBody
        }
        return ScreenFrameBody(frameId: frameId, imageBytes: Data(bytes[(1 + idLength)...]))
    }
}

/// Monotonic, wrapping, per-channel sequence counters. Thread-safe.
public final class ChannelSequencer: @unchecked Sendable {
    private var counters: [BinaryChannel: UInt16] = [:]
    private let lock = NSLock()

    public init() {}

    /// Returns the next sequence number for `channel`, starting at 0 and wrapping at 65535.
    public func next(_ channel: BinaryChannel) -> UInt16 {
        lock.lock()
        defer { lock.unlock() }
        let current = counters[channel] ?? 0
        counters[channel] = current &+ 1
        return current
    }

    public func reset() {
        lock.lock()
        counters.removeAll()
        lock.unlock()
    }
}
