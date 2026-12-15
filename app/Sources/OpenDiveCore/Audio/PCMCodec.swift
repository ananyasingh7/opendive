// ABOUTME: PCM sample conversions for the audio channels (contract §3.2).
// ABOUTME: Float → 16-bit LE mic chunks (512 samples), and 32-bit float LE TTS bytes → Float samples.

import Foundation

public enum PCMCodec {
    public static let micSampleRate: Double = 16_000
    public static let ttsSampleRate: Double = 24_000
    /// 32 ms at 16 kHz.
    public static let micChunkSamples = 512
    public static let micChunkBytes = micChunkSamples * 2

    /// Converts float samples (-1...1) to 16-bit signed little-endian bytes, clamping overs.
    public static func int16LEData(from samples: [Float]) -> Data {
        samples.withUnsafeBufferPointer { int16LEData(from: $0) }
    }

    /// Pointer variant (no intermediate array): used straight on the chunker's pending storage.
    public static func int16LEData(from samples: UnsafeBufferPointer<Float>) -> Data {
        var data = Data(count: samples.count * 2)
        data.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: UInt8.self)
            for (i, sample) in samples.enumerated() {
                let clamped = max(-1, min(1, sample.isFinite ? sample : 0))
                let value = Int16(clamped < 0 ? clamped * 32768 : clamped * 32767)
                let bits = UInt16(bitPattern: value).littleEndian
                out[i * 2] = UInt8(truncatingIfNeeded: bits)
                out[i * 2 + 1] = UInt8(truncatingIfNeeded: bits >> 8)
            }
        }
        return data
    }

    /// Decodes 32-bit float little-endian bytes. Trailing partial samples are dropped.
    public static func floatSamples(fromFloat32LE data: Data) -> [Float] {
        let count = data.count / 4
        var samples = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for i in 0..<count {
                let b0 = UInt32(bytes[i * 4])
                let b1 = UInt32(bytes[i * 4 + 1]) << 8
                let b2 = UInt32(bytes[i * 4 + 2]) << 16
                let b3 = UInt32(bytes[i * 4 + 3]) << 24
                samples[i] = Float(bitPattern: b0 | b1 | b2 | b3)
            }
        }
        return samples
    }

    /// Copies 32-bit float LE bytes straight into `destination` (one copy; no intermediate `[Float]`). Returns the
    /// number of samples written (trailing partial samples dropped, at most `capacity`).
    @discardableResult
    public static func copyFloat32LE(_ data: Data, into destination: UnsafeMutablePointer<Float>, capacity: Int) -> Int {
        let count = min(data.count / 4, capacity)
        guard count > 0 else { return 0 }
        data.withUnsafeBytes { raw in
            if UInt32(1).littleEndian == 1 {
                // Little-endian host (all Apple Silicon / Intel Macs): the wire layout is the in-memory layout.
                UnsafeMutableRawPointer(destination).copyMemory(from: raw.baseAddress!, byteCount: count * 4)
            } else {
                let bytes = raw.bindMemory(to: UInt8.self)
                for i in 0..<count {
                    let bits = UInt32(bytes[i * 4]) | UInt32(bytes[i * 4 + 1]) << 8 | UInt32(bytes[i * 4 + 2]) << 16 | UInt32(bytes[i * 4 + 3]) << 24
                    destination[i] = Float(bitPattern: bits)
                }
            }
        }
        return count
    }

    /// Root-mean-square of a block, 0..1.
    public static func rms(_ samples: [Float]) -> Float {
        samples.withUnsafeBufferPointer { rms($0) }
    }

    public static func rms(_ samples: UnsafeBufferPointer<Float>) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for s in samples { sum += s * s }
        return (sum / Float(samples.count)).squareRoot()
    }

    /// Perceptual 0..1 meter for UI from a linear RMS: -60 dBFS → 0, -10 dBFS → 1.
    /// Linear RMS×4 made quiet Bluetooth (AirPods HFP) speech at ~-40 dBFS look like silence.
    public static func meterLevel(rms: Float) -> Float {
        guard rms.isFinite, rms > 0 else { return 0 }
        let decibels = 20 * log10(rms)
        return min(1, max(0, (decibels + 60) / 50))
    }

    /// True when a block is digital silence (all-zero input: TCC-denied mic, muted VoiceProcessing, dead route).
    public static func isDigitalSilence(rms: Float) -> Bool { !(rms > 1e-6) }
}

/// Accumulates arbitrary-length 16 kHz float blocks and emits exact 512-sample Int16 LE chunks.
public struct MicChunker: Sendable {
    private var pending: [Float] = []

    public init() {}

    public var pendingSampleCount: Int { pending.count }

    public mutating func append(_ samples: [Float]) -> [Data] {
        samples.withUnsafeBufferPointer { append($0) }
    }

    /// Pointer variant: chunks are encoded straight from `pending` (no per-chunk array copy) and the consumed prefix is
    /// dropped once per call instead of once per chunk.
    public mutating func append(_ samples: UnsafeBufferPointer<Float>) -> [Data] {
        pending.append(contentsOf: samples)
        return drain()
    }

    /// `count` samples of silence (echo-gated mic blocks) without allocating a zero array.
    public mutating func appendSilence(count: Int) -> [Data] {
        pending.append(contentsOf: repeatElement(0, count: max(0, count)))
        return drain()
    }

    private mutating func drain() -> [Data] {
        let n = PCMCodec.micChunkSamples
        guard pending.count >= n else { return [] }
        let full = pending.count / n
        var chunks: [Data] = []
        chunks.reserveCapacity(full)
        pending.withUnsafeBufferPointer { p in
            for c in 0..<full { chunks.append(PCMCodec.int16LEData(from: UnsafeBufferPointer(rebasing: p[(c * n)..<((c + 1) * n)]))) }
        }
        pending.removeFirst(full * n)
        return chunks
    }

    /// Emits any remainder zero-padded to a full chunk (used on push-to-talk release).
    public mutating func flush() -> Data? {
        guard !pending.isEmpty else { return nil }
        var chunk = pending
        chunk.append(contentsOf: [Float](repeating: 0, count: PCMCodec.micChunkSamples - pending.count))
        pending.removeAll()
        return PCMCodec.int16LEData(from: chunk)
    }

    /// Keeps capacity: reset runs on every muted / PTT-gated tap buffer.
    public mutating func reset() { pending.removeAll(keepingCapacity: true) }
}
