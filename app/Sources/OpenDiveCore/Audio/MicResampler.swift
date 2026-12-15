// ABOUTME: Converts any mic tap format (AirPods HFP 16/24 kHz, 48 kHz stereo webcams, int16, VP multi-channel) to 16 kHz mono float.
// ABOUTME: Two stages: format normalise → explicit mono mix (no converter downmix, which fails for >2ch without a layout) → stateful SRC.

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

    /// Converts one tap buffer. Sample-rate-converter state persists across calls, so streaming is seamless.
    public func convert(_ buffer: AVAudioPCMBuffer) -> [Float] {
        guard buffer.frameLength > 0, let floatBuffer = normalised(buffer),
              let channels = floatBuffer.floatChannelData else { return [] }
        let frames = Int(floatBuffer.frameLength)
        let channelCount = Int(floatBuffer.format.channelCount)

        // Mono mix: average a stereo pair; for ≥3 channels (VoiceProcessing aggregates) channel 0 is the processed voice.
        var mono = [Float](repeating: 0, count: frames)
        if channelCount == 2 {
            let l = channels[0], r = channels[1]
            for i in 0..<frames { mono[i] = (l[i] + r[i]) * 0.5 }
        } else {
            mono.withUnsafeMutableBufferPointer { $0.baseAddress!.update(from: channels[0], count: frames) }
        }
        guard let rateConverter else { return mono }
        return resample(mono, with: rateConverter)
    }

    private func normalised(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let normaliser else { return buffer }
        guard let out = AVAudioPCMBuffer(pcmFormat: floatFormat, frameCapacity: buffer.frameLength) else { return nil }
        do {
            try normaliser.convert(to: out, from: buffer)
        } catch {
            return nil
        }
        return out
    }

    private func resample(_ mono: [Float], with converter: AVAudioConverter) -> [Float] {
        guard let input = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(mono.count)) else { return [] }
        input.frameLength = AVAudioFrameCount(mono.count)
        mono.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: mono.count) }

        let ratio = PCMCodec.micSampleRate / monoFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(mono.count) * ratio + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: capacity) else { return [] }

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
        guard status != .error, let data = out.floatChannelData, out.frameLength > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(out.frameLength)))
    }
}
