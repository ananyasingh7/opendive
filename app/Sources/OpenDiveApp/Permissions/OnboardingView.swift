// ABOUTME: Guided permission onboarding sheet (SPEC §7.1, mockup flow 01): Screen Recording, Accessibility, Microphone,
// ABOUTME: OpenRouter key (Keychain save + verification ping), and local MLX voice model status / download.

import OpenDiveCore
import SwiftUI

struct OnboardingView: View {
    @ObservedObject var permissions: PermissionCenter
    @ObservedObject var model: AppModel
    var onFinish: () -> Void

    @State private var apiKey = ""
    @State private var keyState: KeyState = .unknown
    @State private var downloadRequested = false

    enum KeyState: Equatable {
        case unknown, testing, verified(Int), failed(String)
    }

    private var keyReady: Bool {
        if case .verified = keyState { return true }
        return hasSavedKey
    }

    @State private var hasSavedKey = false

    private var modelsReady: Bool { model.modelsStatus?.allReady == true }

    private var readyCount: Int {
        [permissions.screenRecording, permissions.accessibility, permissions.microphone == .granted, keyReady, modelsReady]
            .filter { $0 }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Set up OpenDive").font(.system(size: 16, weight: .medium)).foregroundStyle(Theme.textPrimary)
                    Text("Grant local macOS permissions and connect OpenRouter before your first session")
                        .font(.system(size: 12.5)).foregroundStyle(Theme.textSecondary)
                }
                Spacer()
                Text("Local Apple Silicon").font(Theme.mono).foregroundStyle(Theme.textMuted)
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 16)
            Divider().overlay(Theme.hairline)

            VStack(spacing: 12) {
                CheckRow(icon: "display", ok: permissions.screenRecording, name: "Screen Recording",
                         detail: "ScreenCaptureKit stream · excludes OpenDive windows · RAM only") {
                    grantButton(permissions.screenRecording) { permissions.requestScreenRecording() }
                }
                CheckRow(icon: "accessibility", ok: permissions.accessibility, name: "Accessibility",
                         detail: "AXUIElement grounding, CGEvent input, and physical mouse takeover") {
                    grantButton(permissions.accessibility) { permissions.requestAccessibility() }
                }
                CheckRow(icon: "mic", ok: permissions.microphone == .granted, name: "Microphone (VoiceProcessingIO AEC)",
                         detail: "Hardware echo cancellation for hands-free barge-in") {
                    grantButton(permissions.microphone == .granted) { permissions.requestMicrophone() }
                }
                CheckRow(icon: "key", ok: keyReady, name: "OpenRouter API key (macOS Keychain)",
                         detail: keyDetail) {
                    HStack(spacing: 6) {
                        SecureField("sk-or-v1-…", text: $apiKey)
                            .graphiteField()
                            .frame(width: 160)
                            .onSubmit(verifyKey)
                        Button(keyButtonTitle, action: verifyKey)
                            .buttonStyle(.graphite(keyReady ? .standard : .primary))
                            .disabled(keyState == .testing || apiKey.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                CheckRow(icon: "arrow.down.circle", ok: modelsReady, name: "Local MLX voice models",
                         detail: model.modelsStatus?.detail.map { "whisper-large-v3-turbo + Kokoro-82M · \($0)" }
                            ?? "whisper-large-v3-turbo (STT) + Kokoro-82M af_heart (TTS)") {
                    HStack(spacing: 8) {
                        if let status = model.modelsStatus, status.downloading {
                            ProgressTrack(progress: status.progress ?? 0).frame(width: 140)
                        }
                        Button(modelsButtonTitle) {
                            downloadRequested = true
                            model.requestModelsDownload()
                        }
                        .buttonStyle(.graphite(modelsReady ? .standard : .primary))
                        .disabled(modelsReady || model.connection != .connected || model.modelsStatus?.downloading == true)
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)
            .padding(.bottom, 20)

            HStack {
                Text("\(readyCount) of 5 steps ready")
                    .font(.system(size: 12)).foregroundStyle(Theme.textMuted)
                    .monospacedDigit()
                Text("· daemon: \(model.daemonStatus)")
                    .font(.system(size: 12)).foregroundStyle(Theme.textMuted)
                    .lineLimit(1)
                Spacer()
                Button("Skip for now", action: onFinish).buttonStyle(.graphite(.ghost))
                Button("Start OpenDive", action: onFinish)
                    .buttonStyle(.graphite(.primary))
                    .disabled(readyCount < 5)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
            .background(Theme.surface0)
        }
        .frame(width: 620)
        .background(Theme.surface1)
        .preferredColorScheme(.dark)
        .onAppear {
            permissions.startPolling()
            hasSavedKey = (KeychainStore.loadAPIKey()?.isEmpty == false)
            model.requestModelsStatus()
        }
        .onDisappear { permissions.stopPolling() }
    }

    private var keyDetail: String {
        switch keyState {
        case .unknown: return hasSavedKey ? "Saved in Keychain · ready (enter a new key to replace)" : "deepseek/deepseek-v4.1-flash-1214 · latency-sorted routing"
        case .testing: return "Testing key with OpenRouter…"
        case .verified(let ms): return "Keychain saved · OpenRouter ping \(ms) ms"
        case .failed(let reason): return reason
        }
    }

    private var keyButtonTitle: String {
        switch keyState {
        case .testing: return "Testing…"
        case .verified: return "Verified"
        default: return hasSavedKey ? "Saved" : "Verify"
        }
    }

    private var modelsButtonTitle: String {
        if modelsReady { return "Ready" }
        if model.modelsStatus?.downloading == true || downloadRequested { return "Downloading…" }
        return "Download"
    }

    @ViewBuilder
    private func grantButton(_ granted: Bool, action: @escaping () -> Void) -> some View {
        Button(granted ? "Granted" : "Grant access", action: action)
            .buttonStyle(.graphite(granted ? .standard : .primary))
            .disabled(granted)
    }

    private func verifyKey() {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        keyState = .testing
        Task {
            do {
                let ms = try await KeychainStore.verify(apiKey: key)
                try KeychainStore.saveAPIKey(key)
                hasSavedKey = true
                keyState = .verified(ms)
                apiKey = ""
                model.pushSettingsToDaemon(includeAPIKey: true)
            } catch {
                keyState = .failed(error.localizedDescription)
            }
        }
    }
}

struct CheckRow<Trailing: View>: View {
    let icon: String
    let ok: Bool
    let name: String
    let detail: String
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: ok ? "checkmark" : icon)
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(ok ? Theme.ok : Theme.textSecondary)
                    .frame(width: 32, height: 32)
                    .background(RoundedRectangle(cornerRadius: 8).fill(ok ? Theme.okSoft : Theme.surface2))
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.textPrimary)
                    Text(detail).font(.system(size: 11.5)).foregroundStyle(Theme.textMuted).lineLimit(2)
                }
            }
            Spacer(minLength: 12)
            trailing()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.surface0))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.hairline, lineWidth: 1))
    }
}

struct ProgressTrack: View {
    let progress: Double
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.surface3)
                Capsule().fill(Theme.act).frame(width: geo.size.width * min(max(progress, 0), 1))
            }
        }
        .frame(height: 6)
        .animation(.linear(duration: 0.18), value: progress)
    }
}
