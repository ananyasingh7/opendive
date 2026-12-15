// ABOUTME: Lock-protected free lists of page-aligned byte buffers, recycled by exact size, so the 60 fps scale/encode
// ABOUTME: path stops paying mmap + page-fault zero-fill for a fresh multi-MB bitmap on every frame.

import Foundation
import os

/// Recycles raw buffers by exact byte count. Bounded: at most `maxPerSize` buffers per size and `maxRetainedBytes`
/// in total. When a returned buffer does not fit, buffers of the least-recently-used *other* sizes are freed to make
/// room (live bench: stale 1440/1024 buffers filled the cap and a new 896 size missed 200/200). Buffers come back with stale contents: callers must overwrite
/// every byte they expose (VImageComposer.scale writes the whole destination).
public final class BufferPool: @unchecked Sendable {
    public static let shared = BufferPool()
    public static let alignment = 64

    private struct State {
        var freeLists: [Int: [UnsafeMutableRawPointer]] = [:]
        var retainedBytes = 0
        var hits = 0
        var misses = 0
        /// Per size: logical time of its last take/give (LRU eviction order).
        var lastUse: [Int: UInt64] = [:]
        var clock: UInt64 = 0

        mutating func touch(_ size: Int) {
            clock &+= 1
            lastUse[size] = clock
        }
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
            s.touch(byteCount)
            guard let pointer = s.freeLists[byteCount]?.popLast() else { s.misses += 1; return nil }
            s.retainedBytes -= byteCount
            s.hits += 1
            return pointer
        }
        return reused ?? UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: Self.alignment)
    }

    public func give(_ pointer: UnsafeMutableRawPointer, byteCount: Int) {
        var evicted: [UnsafeMutableRawPointer] = []
        let kept = state.withLockUnchecked { s -> Bool in
            s.touch(byteCount)
            guard s.freeLists[byteCount, default: []].count < maxPerSize, byteCount <= maxRetainedBytes else { return false }
            // Make room by dropping the least-recently-used other sizes (never the size being returned).
            while s.retainedBytes + byteCount > maxRetainedBytes {
                guard let victim = s.freeLists.keys.filter({ $0 != byteCount && !(s.freeLists[$0]?.isEmpty ?? true) })
                    .min(by: { s.lastUse[$0, default: 0] < s.lastUse[$1, default: 0] }),
                      let freed = s.freeLists[victim]?.popLast() else { return false }
                if s.freeLists[victim]?.isEmpty == true { s.freeLists[victim] = nil }
                s.retainedBytes -= victim
                evicted.append(freed)
            }
            s.freeLists[byteCount, default: []].append(pointer)
            s.retainedBytes += byteCount
            return true
        }
        evicted.forEach { $0.deallocate() } // outside the lock
        if !kept { pointer.deallocate() }
    }

    /// Counters for tests / bench (hits = reused, misses = freshly allocated) and bytes currently parked.
    public var stats: (hits: Int, misses: Int, retainedBytes: Int) {
        state.withLockUnchecked { ($0.hits, $0.misses, $0.retainedBytes) }
    }

    /// Frees everything retained (e.g. on memory pressure or session end).
    public func drain() {
        let lists = state.withLockUnchecked { s -> [Int: [UnsafeMutableRawPointer]] in
            defer { s.freeLists = [:]; s.retainedBytes = 0; s.lastUse = [:] }
            return s.freeLists
        }
        for list in lists.values { list.forEach { $0.deallocate() } }
    }
}
