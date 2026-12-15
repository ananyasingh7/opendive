// ABOUTME: Converts any mic tap format (AirPods HFP 16/24 kHz, 48 kHz stereo webcams, int16, VP multi-channel) to 16 kHz mono float.
// ABOUTME: Two stages: format normalise → explicit mono mix (no converter downmix, which fails for >2ch without a layout) → stateful SRC.
// ABOUTME: Working buffers are reused across tap callbacks (no per-buffer allocations on the audio thread).

import AVFoundation

public final class MicResampler {
    public static let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: PCMCodec.micSampleRate,
                                                   channels: 1, interleaved: false)!

    public let inputFormat: AVAudioFormat
    /// Float32 deinterleaved at the input rate/channel count; nil when the tap already delivers that.
    private let normaliser: AVAudioConverter?
    private let floatFormat: AVAudioFormat
    private let monoFormat: AVAudioFormat
    /// Mono input-rate → 16 kHz; nil when the input is already 16 kHz.
    private let rateConverter: AVAudioConverter?

    public init?(inputFormat: AVAudioFormat) {
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let floatFormat = Self.floatFormat(matching: inputFormat),
              let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputFormat.sampleRate,
                                             channels: 1, interleaved: false)
        else { return nil }
        self.inputFormat = inputFormat
        self.floatFormat = floatFormat
        self.monoFormat = monoFormat

        let needsNormalise = inputFormat.commonFormat != .pcmFormatFloat32 || inputFormat.isInterleaved
        if needsNormalise {
            guard let normaliser = AVAudioConverter(from: inputFormat, to: floatFormat) else { return nil }
            self.normaliser = normaliser
        } else {
            normaliser = nil
        }
        if inputFormat.sampleRate == PCMCodec.micSampleRate {
            rateConverter = nil
        } else {
            guard let converter = AVAudioConverter(from: monoFormat, to: Self.outputFormat) else { return nil }
            rateConverter = converter
        }
    }

    /// Float32 deinterleaved twin of the input. >2 channels need an explicit layout, or AVAudioFormat returns nil.
    private static func floatFormat(matching input: AVAudioFormat) -> AVAudioFormat? {
        if input.channelCount <= 2 {
            return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: input.sampleRate,
                                 channels: input.channelCount, interleaved: false)
        }
        let layout = input.channelLayout
            ?? AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | input.channelCount)
        guard let layout else { return nil }
        return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: input.sampleRate, interleaved: false, channelLayout: layout)
    }

    // Reused per-tap working buffers (audio thread only; one resampler per graph). Grown, never shrunk.
    private var normalisedBuffer: AVAudioPCMBuffer?
    /// Two mono buffers used alternately: Core Audio requires input handed to the converter to stay valid until its
    /// input block is called again, which only happens inside the *next* convert call.
    private var monoBuffers: [AVAudioPCMBuffer?] = [nil, nil]
    private var monoIndex = 0
    private var outputBuffer: AVAudioPCMBuffer?

    /// Converts one tap buffer. Sample-rate-converter state persists across calls, so streaming is seamless.
    public func convert(_ buffer: AVAudioPCMBuffer) -> [Float] {
        withConverted(buffer) { Array($0) } ?? []
    }

    /// Allocation-free variant: `body` sees the 16 kHz mono samples in reused storage, valid only during the call.
    /// Returns nil (body not called) when the buffer produced no output.
    public func withConverted<R>(_ buffer: AVAudioPCMBuffer, _ body: (UnsafeBufferPointer<Float>) -> R) -> R? {
        guard buffer.frameLength > 0, let floatBuffer = normalised(buffer),
              let channels = floatBuffer.floatChannelData else { return nil }
        let frames = Int(floatBuffer.frameLength)
        let channelCount = Int(floatBuffer.format.channelCount)

        // Mono, 16 kHz already: hand channel 0 over without any copy.
        if rateConverter == nil, channelCount != 2 {
            return body(UnsafeBufferPointer(start: channels[0], count: frames))
        }
        guard let mono = reusable(&monoBuffers[monoIndex], format: monoFormat, frames: frames),
              let monoData = mono.floatChannelData?[0] else { return nil }
        monoIndex ^= 1
        mono.frameLength = AVAudioFrameCount(frames)
        // Mono mix: average a stereo pair; for ≥3 channels (VoiceProcessing aggregates) channel 0 is the processed voice.
        if channelCount == 2 {
            let l = channels[0], r = channels[1]
            for i in 0..<frames { monoData[i] = (l[i] + r[i]) * 0.5 }
        } else {
            monoData.update(from: channels[0], count: frames)
        }
        guard let rateConverter else { return body(UnsafeBufferPointer(start: monoData, count: frames)) }
        guard let out = resample(mono, with: rateConverter), let data = out.floatChannelData else { return nil }
        return body(UnsafeBufferPointer(start: data[0], count: Int(out.frameLength)))
    }

    /// `slot` if it can hold `frames`, otherwise a new (larger) buffer stored back into `slot`.
    private func reusable(_ slot: inout AVAudioPCMBuffer?, format: AVAudioFormat, frames: Int) -> AVAudioPCMBuffer? {
        if let existing = slot, Int(existing.frameCapacity) >= frames { return existing }
        let fresh = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(frames, 256)))
        slot = fresh
        return fresh
    }

    private func normalised(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let normaliser else { return buffer }
        guard let out = reusable(&normalisedBuffer, format: floatFormat, frames: Int(buffer.frameLength)) else { return nil }
        out.frameLength = 0
        do {
            try normaliser.convert(to: out, from: buffer)
        } catch {
            return nil
        }
        return out
    }

    private func resample(_ input: AVAudioPCMBuffer, with converter: AVAudioConverter) -> AVAudioPCMBuffer? {
        let ratio = PCMCodec.micSampleRate / monoFormat.sampleRate
        let capacity = Int(Double(input.frameLength) * ratio + 64)
        guard let out = reusable(&outputBuffer, format: Self.outputFormat, frames: capacity) else { return nil }
        out.frameLength = 0

        var consumed = false
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, inputStatus in
            if consumed {
                // .noDataNow (not .endOfStream) keeps the converter primed for the next tap buffer.
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, out.frameLength > 0 else { return nil }
        return out
    }
}
