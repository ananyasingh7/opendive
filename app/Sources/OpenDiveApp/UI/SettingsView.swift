// ABOUTME: Native Settings window (mockup flow 07): Model & routing, Local voice, Privacy & safety, Shortcuts & display.
// ABOUTME: Changes persist to SettingsStore / Keychain and are pushed live to the daemon via session.config_update.

import AppKit
import Carbon.HIToolbox
import OpenDiveCore
import SwiftUI

struct SettingsView: View {
    enum Pane: String, CaseIterable, Identifiable {
        case model = "Model & routing"
        case voice = "Local voice"
        case privacy = "Privacy & safety"
        case shortcuts = "Shortcuts & display"
        var id: String { rawValue }
    }

    @ObservedObject var model: AppModel
    @ObservedObject var settings: SettingsStore
    var onHotkeyChange: (HotkeySpec) -> Void
    var onDone: () -> Void
    var onResetOrb: () -> Void = {}

    @State private var pane: Pane = .model

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("OpenDive settings").font(.system(size: 16, weight: .medium)).foregroundStyle(Theme.textPrimary)
                    Text("Local daemon on 127.0.0.1 · \(model.daemonStatus) · Ephemeral RAM-only media")
                        .font(.system(size: 12.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
                Spacer()
                Button("Done", action: onDone).buttonStyle(.graphite).keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 16)
            Divider().overlay(Theme.hairline)

            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Pane.allCases) { item in
                        Button { pane = item } label: {
                            HStack(spacing: 8) {
                                Text(item.rawValue).font(.system(size: 12.5)).lineLimit(1)
                                Spacer()
                            }
                            .foregroundStyle(pane == item ? Theme.textPrimary : Theme.textSecondary)
                            .padding(.horizontal, 10)
                            .frame(height: 32)
                            .background(RoundedRectangle(cornerRadius: 7).fill(pane == item ? Theme.surface2 : .clear))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 12)
                .frame(width: 184)
                .background(Theme.surface0)
                Divider().overlay(Theme.hairline)

                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        switch pane {
                        case .model: ModelPane(model: model, settings: settings)
                        case .voice: VoicePane(model: model, settings: settings)
                        case .privacy: PrivacyPane(model: model, settings: settings)
                        case .shortcuts: ShortcutsPane(model: model, settings: settings, onHotkeyChange: onHotkeyChange, onResetOrb: onResetOrb)
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 20)
                }
            }
            .frame(minHeight: 410)
        }
        .frame(width: 720)
        .background(Theme.surface1)
        .preferredColorScheme(.dark)
    }
}

// MARK: - Rows

struct SettingRow<Trailing: View>: View {
    let label: String
    let help: String
    var last = false
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(label).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.textPrimary)
                    Text(help).font(.system(size: 11.5)).foregroundStyle(Theme.textMuted).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 16)
                // Controls keep their natural width; the label column wraps instead.
                trailing().fixedSize()
            }
            .padding(.bottom, last ? 0 : 14)
            if !last { Divider().overlay(Theme.hairline) }
        }
    }
}

// MARK: - Panes

private struct ModelPane: View {
    @ObservedObject var model: AppModel
    @ObservedObject var settings: SettingsStore
    @State private var modelDraft = ""
    @State private var capDraft = ""
    @State private var keyDraft = ""
    @State private var keyStatus = KeychainStore.loadAPIKey() == nil ? "Not set" : "Saved in Keychain"

    var body: some View {
        SettingRow(label: "OpenRouter model", help: "Hot-swappable vision + parallel tool model") {
            TextField("", text: $modelDraft)
                .graphiteField()
                .frame(width: 264)
                .onSubmit(commitModel)
                .onAppear { modelDraft = settings.model }
        }
        SettingRow(label: "OpenRouter API key", help: "Stored in macOS Keychain (com.opendive.openrouter) · \(keyStatus)") {
            HStack(spacing: 6) {
                SecureField("sk-or-v1-…", text: $keyDraft).graphiteField().frame(width: 150).onSubmit(saveKey)
                Button("Save", action: saveKey).buttonStyle(.graphite).disabled(keyDraft.isEmpty)
            }
        }
        SettingRow(label: "Sort providers by lowest latency", help: "provider: { sort: \"latency\", require_parameters: true }") {
            GraphiteToggle(isOn: binding(\.sortLatency))
        }
        SettingRow(label: "Zero Data Retention providers only", help: "Restricts routing to OpenRouter ZDR hosts") {
            GraphiteToggle(isOn: binding(\.zdrOnly))
        }
        SettingRow(label: "Per-session spend cap", help: "Pauses cleanly with a +$0.50 continue prompt when reached. Empty = off", last: true) {
            TextField("Off", text: $capDraft)
                .graphiteField()
                .multilineTextAlignment(.trailing)
                .frame(width: 88)
                .onSubmit(commitCap)
                .onAppear { capDraft = settings.spendCapUsd.map { String(format: "$%.2f", $0) } ?? "" }
        }
    }

    private func binding(_ keyPath: ReferenceWritableKeyPath<SettingsStore, Bool>) -> Binding<Bool> {
        Binding(get: { settings[keyPath: keyPath] }, set: {
            settings[keyPath: keyPath] = $0
            model.pushSettingsToDaemon()
        })
    }

    private func commitModel() {
        let trimmed = modelDraft.trimmingCharacters(in: .whitespaces)
        settings.model = trimmed.isEmpty ? SettingsStore.defaultModel : trimmed
        modelDraft = settings.model
        model.pushSettingsToDaemon()
    }

    private func commitCap() {
        let digits = capDraft.trimmingCharacters(in: CharacterSet(charactersIn: "$ "))
        if let value = Double(digits), value > 0 {
            settings.spendCapUsd = value
            capDraft = String(format: "$%.2f", value)
        } else {
            settings.spendCapUsd = nil
            capDraft = ""
        }
        model.pushSettingsToDaemon()
    }

    private func saveKey() {
        do {
            try KeychainStore.saveAPIKey(keyDraft)
            keyDraft = ""
            keyStatus = "Saved in Keychain"
            model.pushSettingsToDaemon(includeAPIKey: true)
        } catch {
            keyStatus = error.localizedDescription
        }
    }
}

private struct VoicePane: View {
    @ObservedObject var model: AppModel
    @ObservedObject var settings: SettingsStore

    var body: some View {
        SettingRow(label: "Voice responses", help: "Speak replies aloud. Off: replies appear as text only · also in the orb and menu bar") {
            GraphiteToggle(isOn: Binding(get: { settings.ttsEnabled }, set: { model.setTTSEnabled($0) }))
        }
        SettingRow(label: "Interrupt by talking", help: "Speak over OpenDive to cut it off, even on AirPods without echo cancellation. Click the orb or press Esc any time") {
            GraphiteToggle(isOn: Binding(get: { settings.voiceBargeIn }, set: { model.setVoiceBargeIn($0) }))
        }
        SettingRow(label: "Kokoro-82M voice preset", help: "100% local MLX synthesis · 24 kHz streaming") {
            Picker("", selection: Binding(get: { settings.voice }, set: {
                settings.voice = $0
                model.pushSettingsToDaemon()
            })) {
                ForEach(SettingsStore.voices, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden()
            .frame(width: 160)
        }
        SettingRow(label: "Hardware AEC (VoiceProcessingIO)", help: "Cancels OpenDive TTS output from the mic for hands-free barge-in. Applies next session") {
            GraphiteToggle(isOn: Binding(get: { settings.aecEnabled }, set: { settings.aecEnabled = $0 }))
        }
        SettingRow(label: "Push-to-talk", help: "Hold Fn to talk instead of continuous Silero VAD listening") {
            GraphiteToggle(isOn: Binding(get: { settings.pttEnabled }, set: {
                settings.pttEnabled = $0
                model.pushSettingsToDaemon()
            }))
        }
        SettingRow(label: "Voice models", help: model.modelsStatus.map { "STT \($0.sttReady ? "ready" : "not ready") · TTS \($0.ttsReady ? "ready" : "not ready") · VAD \($0.vadReady ? "ready" : "not ready")" } ?? "Status unknown", last: true) {
            HStack(spacing: 8) {
                if let s = model.modelsStatus, s.downloading { ProgressTrack(progress: s.progress ?? 0).frame(width: 120) }
                Button(model.modelsStatus?.allReady == true ? "Ready" : "Download") { model.requestModelsDownload() }
                    .buttonStyle(.graphite)
                    .disabled(model.modelsStatus?.allReady == true || model.connection != .connected)
            }
        }
    }
}

private struct PrivacyPane: View {
    @ObservedObject var model: AppModel
    @ObservedObject var settings: SettingsStore
    @State private var newApp = ""
    @State private var logsSize: Int64?
    @State private var confirmClear = false

    var body: some View {
        SettingRow(label: "Sensitive app auto-masking", help: "Blacked out in the pixel buffer before encoding; AX tree withheld") {
            Text("\(settings.blocklist.count) apps active").font(Theme.mono).foregroundStyle(Theme.ok)
        }
        VStack(alignment: .leading, spacing: 6) {
            ForEach(settings.blocklist, id: \.self) { name in
                HStack {
                    Text(name).font(.system(size: 12.5)).foregroundStyle(Theme.textPrimary)
                    Spacer()
                    Button {
                        settings.blocklist.removeAll { $0 == name }
                    } label: {
                        Image(systemName: "minus.circle").foregroundStyle(Theme.textMuted)
                    }
                    .buttonStyle(.plain)
                    .help("Remove from blocklist")
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 6).fill(Theme.surface0))
            }
            HStack(spacing: 6) {
                TextField("Add app name", text: $newApp).graphiteField(mono: false).onSubmit(addApp)
                Button("Add", action: addApp).buttonStyle(.graphite).disabled(newApp.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(.bottom, 14)
        Divider().overlay(Theme.hairline)
        SettingRow(label: "Auto-mask AXSecureTextField", help: "Blacks out password inputs before frame encoding") {
            GraphiteToggle(isOn: Binding(get: { settings.maskSecureFields }, set: { settings.maskSecureFields = $0 }))
        }
        SettingRow(label: "Full local debug logging (actions, frames, audio, LLM)",
                   help: "On by default · stays on this Mac in \(Self.logsPathLabel) · API key and session token are never written") {
            GraphiteToggle(isOn: Binding(get: { settings.localTextLog }, set: {
                settings.localTextLog = $0
                model.pushSettingsToDaemon()
            }))
        }
        SettingRow(label: "Debug logs", help: "Folder size: \(logsSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "…") · newest 25 app logs are kept", last: true) {
            HStack(spacing: 6) {
                Button("Open Logs Folder", action: openLogsFolder).buttonStyle(.graphite)
                Button("Clear Logs") { confirmClear = true }.buttonStyle(.graphite(.danger))
            }
        }
        .confirmationDialog("Delete all OpenDive debug logs?", isPresented: $confirmClear) {
            Button("Clear Logs", role: .destructive, action: clearLogs)
        } message: {
            Text("Removes the app and daemon logs, saved frames and audio in \(Self.logsPathLabel).")
        }
        .task {
            // Live size while the pane is open.
            while !Task.isCancelled {
                await refreshLogsSize()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    private static var logsPathLabel: String {
        (FlightRecorder.app.rootDirectory.path as NSString).abbreviatingWithTildeInPath
    }

    private func openLogsFolder() {
        let root = FlightRecorder.app.rootDirectory
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        Flight.rec("settings", "open_logs_folder", ["path": .string(root.path)])
        NSWorkspace.shared.open(root)
    }

    private func clearLogs() {
        Task {
            await Task.detached(priority: .utility) { FlightRecorder.app.clear() }.value
            await refreshLogsSize()
        }
    }

    private func refreshLogsSize() async {
        logsSize = await Task.detached(priority: .utility) { FlightRecorder.app.directorySize() }.value
    }

    private func addApp() {
        let name = newApp.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !settings.blocklist.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) else { return }
        settings.blocklist.append(name)
        newApp = ""
    }
}

private struct ShortcutsPane: View {
    @ObservedObject var model: AppModel
    @ObservedObject var settings: SettingsStore
    var onHotkeyChange: (HotkeySpec) -> Void
    var onResetOrb: () -> Void
    @State private var recording = false
    @State private var monitor: Any?

    var body: some View {
        SettingRow(label: "Global start / stop hotkey", help: "Starts when idle, immediately ends an active session") {
            HStack(spacing: 8) {
                Keycap(text: recording ? "Press keys…" : settings.hotkey.displayString)
                Button(recording ? "Cancel" : "Change") { recording ? stopRecording() : startRecording() }
                    .buttonStyle(.graphite)
                if settings.hotkey != .default {
                    Button("Reset") {
                        settings.hotkey = .default
                        onHotkeyChange(.default)
                    }
                    .buttonStyle(.graphite(.ghost))
                }
            }
        }
        .onAppear { model.refreshHotkeyConflicts() } // Settings open: re-read other apps' shortcuts
        if !model.hotkeyConflicts.isEmpty {
            HotkeyConflictBanner(model: model, settings: settings).padding(.vertical, 6)
        }
        SettingRow(label: "Emergency kill shortcut", help: "Global CGEventTap double-press within 400 ms") {
            HStack(spacing: 4) { Keycap(text: "Esc"); Keycap(text: "Esc") }
        }
        SettingRow(label: "Silence speech", help: "A single Esc (or a click on the orb) stops OpenDive talking instantly") {
            Keycap(text: "Esc")
        }
        SettingRow(label: "Show orb between sessions", help: "Standby orb stays on screen; drag it anywhere — it never moves on its own") {
            HStack(spacing: 8) {
                Button("Reset position", action: onResetOrb).buttonStyle(.graphite(.ghost))
                GraphiteToggle(isOn: Binding(get: { settings.showOrbWhenIdle }, set: { settings.showOrbWhenIdle = $0 }))
            }
        }
        SettingRow(label: "Active display capture", help: "Target monitor for ScreenCaptureKit") {
            Picker("", selection: Binding(get: { model.selectedDisplayID ?? 0 }, set: { model.selectDisplay($0) })) {
                ForEach(model.displays) { Text($0.name).tag($0.id) }
            }
            .labelsHidden()
            .frame(width: 200)
        }
        SettingRow(label: "Daemon project folder", help: "Auto-discovered from the app location. Override if the repo lives elsewhere", last: true) {
            HStack(spacing: 6) {
                Text(settings.daemonDirectory.isEmpty ? "Automatic" : (settings.daemonDirectory as NSString).abbreviatingWithTildeInPath)
                    .font(Theme.mono).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: 160, alignment: .trailing)
                Button("Choose…", action: chooseDaemonDir).buttonStyle(.graphite)
            }
        }
        .onDisappear(perform: stopRecording)
    }

    private func startRecording() {
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            var carbon: UInt32 = 0
            if flags.contains(.command) { carbon |= HotkeySpec.carbonCmd }
            if flags.contains(.option) { carbon |= HotkeySpec.carbonOption }
            if flags.contains(.control) { carbon |= HotkeySpec.carbonControl }
            if flags.contains(.shift) { carbon |= HotkeySpec.carbonShift }
            if event.keyCode == UInt16(kVK_Escape) && carbon == 0 {
                stopRecording()
                return nil
            }
            let spec = HotkeySpec(keyCode: UInt32(event.keyCode), carbonModifiers: carbon)
            guard spec.isValid else { return nil } // require ⌘/⌥/⌃
            settings.hotkey = spec
            onHotkeyChange(spec)
            stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        recording = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func chooseDaemonDir() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Use folder"
        panel.message = "Select the opendive daemon/ folder (contains pyproject.toml)"
        if panel.runModal() == .OK, let url = panel.url {
            settings.daemonDirectory = url.path
            model.restartDaemon()
        }
    }
}
