// ABOUTME: System-wide hotkey via Carbon RegisterEventHotKey (default ⌥ ⇧ + Space), re-registerable at runtime.
// ABOUTME: Works without Accessibility permission, so the hotkey is available from first launch.

import Carbon.HIToolbox
import Foundation
import OpenDiveCore
import os

@MainActor
final class GlobalHotkey {
    private static let signature: OSType = 0x4F_44_56_48 // "ODVH"
    private let log = Logger(subsystem: "com.opendive.app", category: "hotkey")
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let action: () -> Void

    init(action: @escaping () -> Void) {
        self.action = action
        installHandler()
    }

    /// Returns the Carbon status (noErr, or e.g. eventHotKeyExistsErr -9878). Note macOS does not report a clash
    /// with *another process* here: that is what `HotkeyConflictScanner` is for.
    @discardableResult
    func register(_ spec: HotkeySpec) -> OSStatus {
        unregister()
        let id = EventHotKeyID(signature: Self.signature, id: 1)
        let status = RegisterEventHotKey(spec.keyCode, spec.carbonModifiers, id, GetApplicationEventTarget(), 0, &hotKeyRef)
        if status == noErr {
            log.info("registered hotkey \(spec.displayString, privacy: .public)")
        } else {
            log.error("RegisterEventHotKey \(spec.displayString, privacy: .public) failed: \(GlobalHotkeyStatus.describe(status), privacy: .public)")
        }
        return status
    }

    func unregister() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        hotKeyRef = nil
    }

    private func installHandler() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let callback: EventHandlerUPP = { _, event, userData in
            guard let userData, let event else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard id.signature == GlobalHotkey.signature else { return OSStatus(eventNotHandledErr) }
            let me = Unmanaged<GlobalHotkey>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async { MainActor.assumeIsolated { me.action() } }
            return noErr
        }
        InstallEventHandler(GetApplicationEventTarget(), callback, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handlerRef)
    }
}

enum GlobalHotkeyStatus {
    static func describe(_ status: OSStatus?) -> String {
        switch status {
        case nil: return "not_registered"
        case noErr: return "ok"
        case OSStatus(eventHotKeyExistsErr): return "eventHotKeyExistsErr(-9878): already registered"
        case OSStatus(eventHotKeyInvalidErr): return "eventHotKeyInvalidErr(-9879): invalid key combination"
        case let other?: return "error(\(other))"
        }
    }
}
