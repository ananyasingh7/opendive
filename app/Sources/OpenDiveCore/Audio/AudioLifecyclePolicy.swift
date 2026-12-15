// ABOUTME: Pure decision logic for the audio engine lifecycle: whether to attempt VoiceProcessingIO on a route, whether a
// ABOUTME: configuration-change notification warrants a restart (settle window, unchanged route), and a restart circuit breaker.

import Foundation

/// Snapshot of the default input/output devices (CoreAudio UIDs and Bluetooth transport).
public struct AudioRoute: Equatable, Sendable {
    public var inputUID: String?
    public var outputUID: String?
    public var inputName: String?
    public var inputIsBluetooth: Bool
    public var outputIsBluetooth: Bool

    public init(inputUID: String?, outputUID: String?, inputName: String? = nil,
                inputIsBluetooth: Bool = false, outputIsBluetooth: Bool = false) {
        self.inputUID = inputUID
        self.outputUID = outputUID
        self.inputName = inputName
        self.inputIsBluetooth = inputIsBluetooth
        self.outputIsBluetooth = outputIsBluetooth
    }

    public var involvesBluetooth: Bool { inputIsBluetooth || outputIsBluetooth }

    /// Same physical devices (names/transport may be re-read slightly differently; UIDs are what matter).
    public func sameDevices(as other: AudioRoute) -> Bool {
        inputUID == other.inputUID && outputUID == other.outputUID
    }
}

public enum AECDecision: Equatable, Sendable {
    case attempt
    case notRequested
    /// VP's aggregate device fails on Bluetooth HFP (-10875) and the failed attempt costs seconds of route thrash.
    case skipBluetooth
    /// VP already failed on this device during this app run.
    case skipPreviouslyFailed

    public var shouldAttempt: Bool { self == .attempt }

    public var userFacingReason: String? {
        switch self {
        case .attempt, .notRequested: return nil
        case .skipBluetooth: return "echo cancellation is unavailable on Bluetooth headsets"
        case .skipPreviouslyFailed: return "echo cancellation failed on this device"
        }
    }

    /// Route-aware wording: a wired/USB mic with only Bluetooth output (Yeti + AirPods) is not a "headset".
    public func userFacingReason(route: AudioRoute) -> String? {
        if self == .skipBluetooth, route.outputIsBluetooth, !route.inputIsBluetooth {
            return "echo cancellation skipped: Bluetooth output"
        }
        return userFacingReason
    }
}

public enum ConfigChangeDecision: Equatable, Sendable {
    /// Trailing notification while the route settles right after a start (AirPods fire one ~120 ms later).
    case ignoreSettling
    /// Engine still running on the same devices: nothing to do.
    case ignoreUnchanged
    case restart
    /// Too many restarts in the window: stop retrying until the user explicitly restarts audio.
    case circuitOpen
}

public struct AudioLifecyclePolicy: Sendable {
    public static let debounce: TimeInterval = 0.5
    public static let settleWindow: TimeInterval = 1.5
    public static let breakerWindow: TimeInterval = 30
    public static let breakerMaxRestarts = 3

    public private(set) var failedAECDeviceUIDs: Set<String> = []
    private var restartTimes: [Date] = []
    /// Latched once tripped: a sliding window alone would still let a slow (e.g. 9 s) loop run forever.
    public private(set) var breakerOpen = false

    public init() {}

    public func aecDecision(requested: Bool, route: AudioRoute) -> AECDecision {
        guard requested else { return .notRequested }
        if route.involvesBluetooth { return .skipBluetooth }
        for uid in [route.inputUID, route.outputUID].compactMap({ $0 }) where failedAECDeviceUIDs.contains(uid) {
            return .skipPreviouslyFailed
        }
        return .attempt
    }

    /// Remembers both ends of the route: VP binds input and output into one aggregate, so either may be the culprit.
    public mutating func recordAECFailure(route: AudioRoute) {
        for uid in [route.inputUID, route.outputUID].compactMap({ $0 }) { failedAECDeviceUIDs.insert(uid) }
    }

    /// An explicit user start (session start, mic re-enable) closes the breaker; remembered AEC failures persist.
    public mutating func resetBreaker() {
        restartTimes.removeAll()
        breakerOpen = false
    }

    /// - Parameters:
    ///   - firstNotificationAt: time of the first notification in the debounced burst.
    ///   - startedAt: when the current graph finished starting (nil if not running).
    public mutating func evaluateConfigChange(firstNotificationAt: Date, now: Date, startedAt: Date?, engineRunning: Bool,
                                              routeAtStart: AudioRoute?, currentRoute: AudioRoute) -> ConfigChangeDecision {
        let sameRoute = routeAtStart.map { $0.sameDevices(as: currentRoute) } ?? false
        if engineRunning, sameRoute {
            if let startedAt, firstNotificationAt.timeIntervalSince(startedAt) < Self.settleWindow { return .ignoreSettling }
            return .ignoreUnchanged
        }
        if breakerOpen { return .circuitOpen }
        restartTimes.removeAll { now.timeIntervalSince($0) > Self.breakerWindow }
        guard restartTimes.count < Self.breakerMaxRestarts else {
            breakerOpen = true
            return .circuitOpen
        }
        restartTimes.append(now)
        return .restart
    }
}
