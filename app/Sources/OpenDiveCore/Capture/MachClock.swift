// ABOUTME: Monotonic clock helpers on the mach_absolute_time timebase (the clock of SCStreamFrameInfo.displayTime),
// ABOUTME: so frame display times, input timestamps and IPC `timing` fields are all comparable nanoseconds.

import Darwin
import Foundation

public enum MachClock {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    /// Now, in nanoseconds since boot (same clock as `DispatchTime.now().uptimeNanoseconds`).
    @inline(__always) public static func nowNs() -> UInt64 { ns(fromTicks: mach_absolute_time()) }

    public static func ns(fromTicks ticks: UInt64) -> UInt64 {
        let info = timebase
        if info.numer == info.denom { return ticks }
        return ticks / UInt64(info.denom) * UInt64(info.numer) + ticks % UInt64(info.denom) * UInt64(info.numer) / UInt64(info.denom)
    }

    @inline(__always) public static func ms(_ ns: UInt64) -> Double { Double(ns) / 1e6 }
    @inline(__always) public static func ms(from start: UInt64, to end: UInt64) -> Double { Double(Int64(bitPattern: end &- start)) / 1e6 }

    /// Maps a wall-clock Date to the monotonic clock (for legacy Date-based waits).
    public static func ns(for date: Date) -> UInt64 {
        let delta = date.timeIntervalSinceNow
        let now = nowNs()
        if delta >= 0 { return now &+ UInt64(delta * 1e9) }
        let back = UInt64(min(-delta, Double(now) / 1e9) * 1e9)
        return now - back
    }
}
