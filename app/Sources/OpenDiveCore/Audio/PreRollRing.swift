// ABOUTME: Fixed-capacity float ring (allocated once) holding the last ~0.5 s of 16 kHz mic audio while the echo gate sends
// ABOUTME: silence, so a voice barge-in can forward the start of the user's utterance instead of losing it. No hot-path allocs.

import Foundation

public struct PreRollRing {
    private var storage: [Float]
    private var writeIndex = 0
    public private(set) var count = 0

    public init(capacity: Int) {
        storage = [Float](repeating: 0, count: max(1, capacity))
    }

    public var capacity: Int { storage.count }

    public mutating func write(_ samples: UnsafeBufferPointer<Float>) {
        let cap = storage.count
        // Only the newest `cap` samples matter.
        let source = samples.count > cap ? UnsafeBufferPointer(rebasing: samples[(samples.count - cap)...]) : samples
        storage.withUnsafeMutableBufferPointer { dst in
            var remaining = source.count
            var offset = 0
            while remaining > 0 {
                let run = min(remaining, cap - writeIndex)
                dst.baseAddress!.advanced(by: writeIndex).update(from: source.baseAddress!.advanced(by: offset), count: run)
                writeIndex = (writeIndex + run) % cap
                offset += run
                remaining -= run
            }
        }
        count = min(cap, count + source.count)
    }

    /// Oldest → newest, as up to two contiguous runs (no copy).
    public func withOrderedRuns<R>(_ body: (UnsafeBufferPointer<Float>, UnsafeBufferPointer<Float>) -> R) -> R {
        storage.withUnsafeBufferPointer { buf in
            let cap = buf.count
            let start = (writeIndex - count + cap) % cap
            if start + count <= cap {
                return body(UnsafeBufferPointer(rebasing: buf[start..<(start + count)]), UnsafeBufferPointer(rebasing: buf[0..<0]))
            }
            return body(UnsafeBufferPointer(rebasing: buf[start..<cap]), UnsafeBufferPointer(rebasing: buf[0..<(count - (cap - start))]))
        }
    }

    public mutating func clear() {
        count = 0
        writeIndex = 0
    }
}
