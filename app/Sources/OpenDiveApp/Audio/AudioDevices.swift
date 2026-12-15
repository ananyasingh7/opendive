// ABOUTME: CoreAudio queries for the default input/output devices: UID, name and transport type (Bluetooth detection).
// ABOUTME: Feeds AudioRoute so the lifecycle policy can skip VoiceProcessingIO on Bluetooth and detect real route changes.

import CoreAudio
import Foundation
import OpenDiveCore

enum AudioDevices {
    /// Current default input/output route. Cheap (a handful of property reads); safe off the main thread.
    static func currentRoute() -> AudioRoute {
        let input = defaultDevice(input: true)
        let output = defaultDevice(input: false)
        return AudioRoute(
            inputUID: input.flatMap { stringProperty(kAudioDevicePropertyDeviceUID, of: $0) },
            outputUID: output.flatMap { stringProperty(kAudioDevicePropertyDeviceUID, of: $0) },
            inputName: input.flatMap { stringProperty(kAudioObjectPropertyName, of: $0) },
            inputIsBluetooth: input.map(isBluetooth) ?? false,
            outputIsBluetooth: output.map(isBluetooth) ?? false)
    }

    private static func defaultDevice(input: Bool) -> AudioObjectID? {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    /// Bluetooth Classic (A2DP/HFP both report 'blue'; the SDK has no separate hands-free constant) or Bluetooth LE.
    private static func isBluetooth(_ device: AudioObjectID) -> Bool {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    private static func stringProperty(_ selector: AudioObjectPropertySelector, of device: AudioObjectID) -> String? {
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}
