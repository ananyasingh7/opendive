// ABOUTME: Phase 4 audio path tests: reused-buffer MicResampler is bit-identical to the pre-Phase-4 allocating version,
// ABOUTME: MicChunker/TTS decode parity, latency-aware echo tail (never below 0.3 s), plus `P4|audio…` microbench rows.

import AVFoundation
import XCTest
@testable import OpenDiveCore

/// The pre-Phase-4 resampler (fresh AVAudioPCMBuffers + arrays on every tap buffer), kept as the parity oracle.
private final class ReferenceResampler {
    let inputFormat: AVAudioFormat
    private let normaliser: AVAudioConverter?
    private let floatFormat: AVAudioFormat
    private let monoFormat: AVAudioFormat
    private let rateConverter: AVAudioConverter?

    init(inputFormat: AVAudioFormat, floatFormat: AVAudioFormat) {
        self.inputFormat = inputFormat
        self.floatFormat = floatFormat
        monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputFormat.sampleRate, channels: 1, interleaved: false)!
        normaliser = inputFormat.commonFormat != .pcmFormatFloat32 || inputFormat.isInterleaved
            ? AVAudioConverter(from: inputFormat, to: floatFormat) : nil
        rateConverter = inputFormat.sampleRate == PCMCodec.micSampleRate ? nil : AVAudioConverter(from: monoFormat, to: MicResampler.outputFormat)
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> [Float] {
        var floatBuffer = buffer
        if let normaliser {
            let out = AVAudioPCMBuffer(pcmFormat: floatFormat, frameCapacity: buffer.frameLength)!
            try? normaliser.convert(to: out, from: buffer)
            floatBuffer = out
        }
        let channels = floatBuffer.floatChannelData!
        let frames = Int(floatBuffer.frameLength)
        var mono = [Float](repeating: 0, count: frames)
        if floatBuffer.format.channelCount == 2 {
            for i in 0..<frames { mono[i] = (channels[0][i] + channels[1][i]) * 0.5 }
        } else {
            for i in 0..<frames { mono[i] = channels[0][i] }
        }
        guard let rateConverter else { return mono }
        let input = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(frames))!
        input.frameLength = AVAudioFrameCount(frames)
        for i in 0..<frames { input.floatChannelData![0][i] = mono[i] }
        let out = AVAudioPCMBuffer(pcmFormat: MicResampler.outputFormat,
                                   frameCapacity: AVAudioFrameCount(Double(frames) * PCMCodec.micSampleRate / monoFormat.sampleRate + 64))!
        var consumed = false
        var error: NSError?
        _ = rateConverter.convert(to: out, error: &error) { _, status in
            if consumed { status.pointee = .noDataNow; return nil }
            consumed = true
            status.pointee = .haveData
            return input
        }
        return Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
    }
}

/// The pre-Phase-4 chunker (per-chunk Array copy + removeFirst per chunk).
private struct ReferenceChunker {
    var pending: [Float] = []
    mutating func append(_ samples: [Float]) -> [Data] {
        pending.append(contentsOf: samples)
        var chunks: [Data] = []
        while pending.count >= 512 {
            let chunk = Array(pending.prefix(512))
            pending.removeFirst(512)
            chunks.append(PCMCodec.int16LEData(from: chunk))
        }
        return chunks
    }
}

private func makeBuffer(_ format: AVAudioFormat, frames: Int, phase: Int) -> AVAudioPCMBuffer {
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
    buffer.frameLength = AVAudioFrameCount(frames)
    let channels = Int(format.channelCount)
    for i in 0..<frames {
        let t = Double(phase + i) / format.sampleRate
        for c in 0..<channels {
            let v = Float(sin(2 * .pi * (440 + Double(c) * 110) * t) * 0.4 + sin(2 * .pi * 3100 * t) * 0.05)
            if format.commonFormat == .pcmFormatInt16 {
                buffer.int16ChannelData![0][i * channels + c] = Int16(v * 32767)
            } else {
                buffer.floatChannelData![c][i] = v
            }
        }
    }
    return buffer
}

final class MicResamplerParityTests: XCTestCase {
    private func formats() -> [(String, AVAudioFormat, AVAudioFormat)] {
        func f(_ rate: Double, _ ch: AVAudioChannelCount) -> AVAudioFormat {
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: ch, interleaved: false)!
        }
        let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 3)!
        let three = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: false, channelLayout: layout)
        let int16 = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: true)!
        return [("airpods_24k_mono", f(24_000, 1), f(24_000, 1)), ("hfp_16k_mono", f(16_000, 1), f(16_000, 1)),
                ("webcam_48k_stereo", f(48_000, 2), f(48_000, 2)), ("builtin_44k1", f(44_100, 1), f(44_100, 1)),
                ("vp_48k_3ch", three, three), ("int16_48k_interleaved", int16, f(48_000, 1)), ("stereo_16k", f(16_000, 2), f(16_000, 2))]
    }

    /// Varying block sizes (growth + reuse + double-buffered SRC input) must not change a single sample.
    func testBitIdenticalToReferenceAcrossFormatsAndBlockSizes() throws {
        for (name, format, floatFormat) in formats() {
            let fast = try XCTUnwrap(MicResampler(inputFormat: format), name)
            let reference = ReferenceResampler(inputFormat: format, floatFormat: floatFormat)
            var phase = 0
            var fastOut: [Float] = [], refOut: [Float] = []
            for block in [1536, 1536, 480, 4096, 1536, 17, 2048, 1536, 1536, 999] {
                let a = makeBuffer(format, frames: block, phase: phase)
                let b = makeBuffer(format, frames: block, phase: phase)
                fastOut += fast.convert(a)
                refOut += reference.convert(b)
                phase += block
            }
            XCTAssertEqual(fastOut.count, refOut.count, name)
            XCTAssertEqual(fastOut, refOut, "\(name): reused-buffer path must be bit-identical")
            XCTAssertGreaterThan(fastOut.count, 0, name)
        }
    }

    func testWithConvertedMatchesConvertAndPassesThroughWithoutCopy() throws {
        let mono16 = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
        let resampler = try XCTUnwrap(MicResampler(inputFormat: mono16))
        let buffer = makeBuffer(mono16, frames: 512, phase: 0)
        let pointer = resampler.withConverted(buffer) { $0.baseAddress }
        XCTAssertEqual(pointer ?? nil, UnsafePointer(buffer.floatChannelData![0]), "16 kHz mono is handed over without a copy")
        let empty = AVAudioPCMBuffer(pcmFormat: mono16, frameCapacity: 16)!
        XCTAssertNil(resampler.withConverted(empty) { _ in true }, "empty buffer → body not called")
    }
}

final class MicChunkerParityTests: XCTestCase {
    func testPointerChunkerMatchesReference() {
        var fast = MicChunker(), reference = ReferenceChunker()
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            let n = Int.random(in: 0...2200, using: &rng)
            let block = (0..<n).map { _ in Float.random(in: -1.2...1.2, using: &rng) }
            XCTAssertEqual(fast.append(block), reference.append(block))
        }
        XCTAssertEqual(fast.pendingSampleCount, reference.pending.count)
    }

    func testAppendSilenceEqualsAppendingZeros() {
        var a = MicChunker(), b = MicChunker()
        _ = a.append([Float](repeating: 0.25, count: 300)); _ = b.append([Float](repeating: 0.25, count: 300))
        XCTAssertEqual(a.appendSilence(count: 1500), b.append([Float](repeating: 0, count: 1500)))
        XCTAssertEqual(a.pendingSampleCount, b.pendingSampleCount)
        XCTAssertEqual(a.appendSilence(count: -5), [])
    }

    func testResetKeepsWorkingAndFlushPads() {
        var c = MicChunker()
        _ = c.append([Float](repeating: 0.1, count: 700))
        c.reset()
        XCTAssertEqual(c.pendingSampleCount, 0)
        XCTAssertNil(c.flush())
        _ = c.append([Float](repeating: 0.1, count: 10))
        XCTAssertEqual(c.flush()?.count, PCMCodec.micChunkBytes)
    }
}

final class TTSDecodeParityTests: XCTestCase {
    func testCopyFloat32LEMatchesDecoder() {
        let samples: [Float] = [0, 1, -1, 0.5, -0.25, .leastNonzeroMagnitude, 123.456, -0.0]
        var data = Data()
        for s in samples { withUnsafeBytes(of: s.bitPattern.littleEndian) { data.append(contentsOf: $0) } }
        data.append(0xAB) // trailing partial sample dropped
        var out = [Float](repeating: .nan, count: 16)
        let n = out.withUnsafeMutableBufferPointer { PCMCodec.copyFloat32LE(data, into: $0.baseAddress!, capacity: 16) }
        XCTAssertEqual(n, samples.count)
        XCTAssertEqual(Array(out.prefix(n)).map(\.bitPattern), PCMCodec.floatSamples(fromFloat32LE: data).map(\.bitPattern))
        XCTAssertTrue(out[n].isNaN, "nothing written past the sample count")
        let clamped = out.withUnsafeMutableBufferPointer { PCMCodec.copyFloat32LE(data, into: $0.baseAddress!, capacity: 3) }
        XCTAssertEqual(clamped, 3)
        XCTAssertEqual(PCMCodec.copyFloat32LE(Data([1, 2]), into: &out, capacity: 16), 0)
    }

    func testPointerRMSMatchesArray() {
        let x: [Float] = (0..<1000).map { Float(sin(Double($0) * 0.1)) }
        XCTAssertEqual(x.withUnsafeBufferPointer { PCMCodec.rms($0) }, PCMCodec.rms(x))
    }
}

final class EchoTailTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 1000)

    private func drained(latency: TimeInterval) -> TTSEchoGate {
        var gate = TTSEchoGate()
        gate.outputLatency = latency
        let epoch = gate.scheduled(duration: 0.5, at: t0)
        gate.playedBack(epoch: epoch, at: t0.addingTimeInterval(0.5))
        return gate
    }

    func testDefaultAndLowLatencyKeepThe300msFloor() {
        XCTAssertEqual(TTSEchoGate().effectiveTail, 0.3)
        XCTAssertEqual(drained(latency: 0.01).effectiveTail, 0.3)
        XCTAssertEqual(drained(latency: 0.15).effectiveTail, 0.3, accuracy: 1e-9)
        let gate = drained(latency: 0.01)
        XCTAssertTrue(gate.isGating(at: t0.addingTimeInterval(0.5 + 0.29)))
        XCTAssertFalse(gate.isGating(at: t0.addingTimeInterval(0.5 + 0.31)))
    }

    func testBluetoothLatencyExtendsTheTail() {
        let gate = drained(latency: 0.25) // AirPods-class output latency
        XCTAssertEqual(gate.effectiveTail, 0.4, accuracy: 1e-9)
        XCTAssertTrue(gate.isGating(at: t0.addingTimeInterval(0.5 + 0.35)), "the last TTS samples are still audible")
        XCTAssertFalse(gate.isGating(at: t0.addingTimeInterval(0.5 + 0.41)))
    }

    func testGarbageLatencyIsIgnoredAndCapped() {
        XCTAssertEqual(drained(latency: -1).effectiveTail, 0.3)
        XCTAssertEqual(drained(latency: .nan).effectiveTail, 0.3)
        XCTAssertEqual(drained(latency: 9).effectiveTail, 1.15, accuracy: 1e-9, "capped at 1 s + decay")
    }

    func testAECStillNeverGates() {
        var gate = drained(latency: 0.25)
        gate.aecActive = true
        XCTAssertFalse(gate.isGating(at: t0.addingTimeInterval(0.6)))
    }
}

/// `P4|audio…` rows (run with `swift test -c release`): old allocating paths vs Phase 4 reuse paths, same run.
final class PhaseFourAudioBench: XCTestCase {
    private func row(_ name: String, _ samples: [Double]) {
        let s = samples.sorted()
        print(String(format: "P4|%@|n=%d|p50=%.4f|p95=%.4f|p99=%.4f|max=%.4f", name, s.count,
                     PerfStats.percentile(s, 0.5), PerfStats.percentile(s, 0.95), PerfStats.percentile(s, 0.99), s.last ?? 0))
    }

    private func time(_ n: Int, _ body: (Int) -> Void) -> [Double] {
        for i in 0..<20 { body(i) }
        return (0..<n).map { i in
            let t0 = MachClock.nowNs()
            body(i)
            return MachClock.ms(from: t0, to: MachClock.nowNs())
        }
    }

    func testAudioHotPaths() {
        #if DEBUG
        let n = 50 // smoke only; numbers come from `swift test -c release`
        #else
        let n = 2000
        #endif
        let stereo48 = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
        let blocks = (0..<8).map { makeBuffer(stereo48, frames: 1536, phase: $0 * 1536) }
        let reference = ReferenceResampler(inputFormat: stereo48, floatFormat: stereo48)
        let fast = MicResampler(inputFormat: stereo48)!
        row("audio_resample_48k_stereo_32ms[old]", time(n) { _ = reference.convert(blocks[$0 % 8]) })
        row("audio_resample_48k_stereo_32ms[new]", time(n) { i in _ = fast.withConverted(blocks[i % 8]) { PCMCodec.rms($0) } })

        let block = [Float](repeating: 0.2, count: 512)
        var refChunker = ReferenceChunker(), fastChunker = MicChunker()
        row("audio_chunker_512[old]", time(n) { _ in _ = refChunker.append(block) })
        row("audio_chunker_512[new]", time(n) { _ in _ = block.withUnsafeBufferPointer { fastChunker.append($0) } })

        let tts = Data(count: 4800 * 4) // 200 ms of 24 kHz TTS
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
        row("audio_tts_chunk_200ms[old]", time(n) { _ in
            let samples = PCMCodec.floatSamples(fromFloat32LE: tts)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))!
            buffer.frameLength = AVAudioFrameCount(samples.count)
            samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        })
        row("audio_tts_chunk_200ms[new]", time(n) { _ in
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
            buffer.frameLength = AVAudioFrameCount(PCMCodec.copyFloat32LE(tts, into: buffer.floatChannelData![0], capacity: 4800))
        })
    }
}
