// ABOUTME: Tiny synthesized earcons (no bundled audio): falling tone when the hands-free mic pauses, rising when it
// ABOUTME: reopens, and a soft two-note chime when a background Hermes job completes. Played quietly via NSSound.

import AppKit

@MainActor
enum Earcons {
    enum Kind { case micPaused, micResumed, jobDone }

    private static var cache: [Kind: NSSound] = [:]

    static func play(_ kind: Kind) {
        let sound = cache[kind] ?? make(kind)
        cache[kind] = sound
        sound?.stop()
        sound?.play()
    }

    private static func make(_ kind: Kind) -> NSSound? {
        let notes: [(from: Double, to: Double, ms: Double)]
        switch kind {
        case .micPaused: notes = [(880, 523, 190)]
        case .micResumed: notes = [(523, 880, 160)]
        case .jobDone: notes = [(988, 988, 90), (1319, 1319, 170)]
        }
        let sound = NSSound(data: wav(notes: notes))
        sound?.volume = kind == .jobDone ? 0.22 : 0.28
        return sound
    }

    /// 16-bit mono 44.1 kHz WAV of sine glides with a short attack and exponential decay (no clicks).
    static func wav(notes: [(from: Double, to: Double, ms: Double)], rate: Double = 44_100) -> Data {
        var samples: [Int16] = []
        for note in notes {
            let count = Int(rate * note.ms / 1000)
            var phase = 0.0
            for i in 0..<count {
                let t = Double(i) / Double(count)
                let freq = note.from * pow(note.to / note.from, t)
                phase += 2 * .pi * freq / rate
                let envelope = min(1, Double(i) / (rate * 0.006)) * exp(-3.2 * t)
                samples.append(Int16(sin(phase) * envelope * 0.6 * Double(Int16.max)))
            }
        }
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let byteCount = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36) + byteCount)
        data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(rate)); append(UInt32(rate) * 2); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(byteCount)
        for sample in samples { append(sample) }
        return data
    }
}
