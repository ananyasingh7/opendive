// ABOUTME: Lock-protected free lists of page-aligned byte buffers, recycled by exact size, so the 60 fps scale/encode
// ABOUTME: path stops paying mmap + page-fault zero-fill for a fresh multi-MB bitmap on every frame.

import Foundation
import os

/// Recycles raw buffers by exact byte count. Bounded: at most `maxPerSize` buffers per size and `maxRetainedBytes`
/// in total; anything beyond that is freed normally. Buffers come back with stale contents: callers must overwrite
/// every byte they expose (VImageComposer.scale writes the whole destination).
public final class BufferPool: @unchecked Sendable {
    public static let shared = BufferPool()
    public static let alignment = 64

    private struct State {
        var freeLists: [Int: [UnsafeMutableRawPointer]] = [:]
        var retainedBytes = 0
        var hits = 0
        var misses = 0
    }

    public let maxPerSize: Int
    public let maxRetainedBytes: Int
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    public init(maxPerSize: Int = 2, maxRetainedBytes: Int = 16 << 20) {
        self.maxPerSize = maxPerSize
        self.maxRetainedBytes = maxRetainedBytes
    }

    deinit { drain() }

    public func take(byteCount: Int) -> UnsafeMutableRawPointer {
        let reused: UnsafeMutableRawPointer? = state.withLockUnchecked { s in
            guard let pointer = s.freeLists[byteCount]?.popLast() else { s.misses += 1; return nil }
            s.retainedBytes -= byteCount
            s.hits += 1
            return pointer
        }
        return reused ?? UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: Self.alignment)
    }

    public func give(_ pointer: UnsafeMutableRawPointer, byteCount: Int) {
        let kept = state.withLockUnchecked { s -> Bool in
            guard s.freeLists[byteCount, default: []].count < maxPerSize, s.retainedBytes + byteCount <= maxRetainedBytes else { return false }
            s.freeLists[byteCount, default: []].append(pointer)
            s.retainedBytes += byteCount
            return true
        }
        if !kept { pointer.deallocate() }
    }

    /// Counters for tests / bench (hits = reused, misses = freshly allocated) and bytes currently parked.
    public var stats: (hits: Int, misses: Int, retainedBytes: Int) {
        state.withLockUnchecked { ($0.hits, $0.misses, $0.retainedBytes) }
    }

    /// Frees everything retained (e.g. on memory pressure or session end).
    public func drain() {
        let lists = state.withLockUnchecked { s -> [Int: [UnsafeMutableRawPointer]] in
            defer { s.freeLists = [:]; s.retainedBytes = 0 }
            return s.freeLists
        }
        for list in lists.values { list.forEach { $0.deallocate() } }
    }
}
