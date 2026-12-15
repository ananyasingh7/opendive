// ABOUTME: Checks and requests macOS permissions (Screen Recording, Accessibility, Microphone) and deep-links to
// ABOUTME: the right System Settings pane. Polled while onboarding is visible so revocations show up live.

import AVFoundation
import AppKit
import ApplicationServices
import Combine
import CoreGraphics

enum PermissionStatus: Equatable {
    case granted, denied, notDetermined
}

@MainActor
final class PermissionCenter: ObservableObject {
    @Published private(set) var screenRecording = false
    @Published private(set) var accessibility = false
    @Published private(set) var microphone: PermissionStatus = .notDetermined

    private var timer: Timer?

    nonisolated static func screenRecordingGranted() -> Bool { CGPreflightScreenCaptureAccess() }

    nonisolated static func microphoneStatus() -> PermissionStatus {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .notDetermined: return .notDetermined
        default: return .denied
        }
    }

    var allSystemPermissionsGranted: Bool { screenRecording && accessibility && microphone == .granted }

    func refresh() {
        let snapshot = (Self.screenRecordingGranted(), AXIsProcessTrusted(), Self.microphoneStatus())
        if lastRecorded.map({ $0 != snapshot }) ?? true {
            lastRecorded = snapshot
            Flight.rec("permissions", "snapshot", ["screen_recording": .bool(snapshot.0), "accessibility": .bool(snapshot.1),
                                                   "microphone": .string("\(snapshot.2)")])
        }
        screenRecording = snapshot.0
        accessibility = snapshot.1
        microphone = snapshot.2
    }
    /// Last permission state written to the flight recorder (recorded on change only; polled at 1 Hz).
    private var lastRecorded: (Bool, Bool, PermissionStatus)?

    func startPolling() {
        refresh()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func stopPolling() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: Requests

    func requestScreenRecording() {
        if !CGRequestScreenCaptureAccess() {
            open("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        }
        refresh()
    }

    func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) {
            open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        }
        refresh()
    }

    func requestMicrophone() {
        switch Self.microphoneStatus() {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                Task { @MainActor [weak self] in self?.refresh() }
            }
        case .denied:
            open("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        case .granted:
            break
        }
    }

    private func open(_ urlString: String) {
        if let url = URL(string: urlString) { NSWorkspace.shared.open(url) }
    }
}
