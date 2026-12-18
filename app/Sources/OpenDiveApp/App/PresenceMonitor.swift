// ABOUTME: Native presence signals for the hands-free gate: screen lock (distributed notifications), display sleep
// ABOUTME: (NSWorkspace), other processes capturing the mic (CoreAudio process objects), and HID idle seconds.

import AppKit
import CoreAudio
import CoreGraphics
import Foundation
import os

@MainActor
final class PresenceMonitor {
    private let log = Logger(subsystem: "com.opendive.app", category: "presence")

    var onScreenLocked: ((Bool) -> Void)?
    var onDisplayAsleep: ((Bool) -> Void)?
    var onOtherMicActive: ((Bool) -> Void)?

    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var micPoll: Timer?
    private var lastOtherMic = false
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    /// Always-on system listeners that hold an input stream without being "a call" (Siri / dictation / Voice Control).
    static let ignoredInputBundlePrefixes = ["com.apple.corespeechd", "com.apple.siri", "com.apple.assistant",
                                             "com.apple.SpeechRecognitionCore", "com.apple.speech", "com.apple.dictation",
                                             "com.apple.accessibility", "com.apple.audio.coreaudiod"]

    /// Seconds since the last physical keyboard / mouse event in this login session.
    static func hidIdleSeconds() -> Double {
        guard let anyInput = CGEventType(rawValue: ~0) else { return 0 }
        return max(0, CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput))
    }

    /// Starts lock / sleep observers (cheap, event-driven) — once, at launch.
    func start() {
        guard observers.isEmpty else { return }
        let distributed = DistributedNotificationCenter.default()
        observe(distributed, "com.apple.screenIsLocked") { [weak self] in self?.onScreenLocked?(true) }
        observe(distributed, "com.apple.screenIsUnlocked") { [weak self] in self?.onScreenLocked?(false) }
        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.screensDidSleepNotification.rawValue) { [weak self] in self?.onDisplayAsleep?(true) }
        observe(workspace, NSWorkspace.screensDidWakeNotification.rawValue) { [weak self] in self?.onDisplayAsleep?(false) }
    }

    private func observe(_ center: NotificationCenter, _ name: String, _ handler: @escaping @MainActor () -> Void) {
        let token = center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { handler() }
        }
        observers.append((center, token))
    }

    /// Polls for other mic users every 2 s while a hands-free session runs (one CoreAudio property read per process).
    func setMicPolling(_ on: Bool) {
        if !on {
            micPoll?.invalidate()
            micPoll = nil
            if lastOtherMic {
                lastOtherMic = false
                onOtherMicActive?(false)
            }
            return
        }
        guard micPoll == nil else { return }
        pollMic()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollMic() }
        }
        RunLoop.main.add(timer, forMode: .common)
        micPoll = timer
    }

    private func pollMic() {
        let others = Self.otherInputProcesses(excluding: ownPID)
        let active = !others.isEmpty
        guard active != lastOtherMic else { return }
        lastOtherMic = active
        log.notice("other mic user \(active ? "started" : "ended", privacy: .public): \(others.joined(separator: ","), privacy: .public)")
        Flight.rec("presence", "other_mic", ["active": .bool(active), "processes": .array(others.map { .string($0) })])
        onOtherMicActive?(active)
    }

    /// Bundle ids (or `pid:N`) of processes other than us currently running audio input.
    static func otherInputProcesses(excluding ownPID: pid_t) -> [String] {
        guard #available(macOS 14.2, *) else { return [] }
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        var found: [String] = []
        for id in ids {
            guard uint32(id, kAudioProcessPropertyIsRunningInput) != 0 else { continue }
            let pid = pid_t(bitPattern: uint32(id, kAudioProcessPropertyPID))
            guard pid != ownPID else { continue }
            let bundle = bundleID(id)
            if let bundle, ignoredInputBundlePrefixes.contains(where: { bundle.hasPrefix($0) }) { continue }
            found.append(bundle ?? "pid:\(pid)")
        }
        return found
    }

    private static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : 0
    }

    @available(macOS 14.2, *)
    private static func bundleID(_ object: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr,
              let string = value?.takeRetainedValue() as String?, !string.isEmpty else { return nil }
        return string
    }
}
