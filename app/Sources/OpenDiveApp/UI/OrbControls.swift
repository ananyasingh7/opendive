// ABOUTME: On-demand compact controls next to the orb (command input, voice on/off, interrupt, Act/Guide, speed, mic, pause,
// ABOUTME: session, display, transcript, settings) and the whisper caption pill. Both live in their own panels, never the orb's.

import OpenDiveCore
import SwiftUI

struct OrbControlsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var settings: SettingsStore
    var openSettings: () -> Void
    @State private var draft = ""
    @FocusState private var inputFocused: Bool

    static let width: CGFloat = 332

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if !model.hotkeyConflicts.isEmpty {
                HotkeyConflictBanner(model: model, settings: settings, compact: true)
            }
            commandField
            HStack(spacing: 8) {
                SegmentedPair(
                    left: ("Act", model.mode == .act), right: ("Guide", model.mode == .guide),
                    rightActiveFill: Theme.guideSoft, rightActiveText: Theme.guideText,
                    onLeft: { model.setMode(.act) }, onRight: { model.setMode(.guide) })
                    .help("Act controls mouse and keyboard; Guide only annotates")
                SegmentedPair(
                    left: ("Normal", model.speed == .normal), right: ("Fastest", model.speed == .fastest),
                    rightActiveFill: Theme.actSoft, rightActiveText: Theme.actText,
                    onLeft: { model.setSpeed(.normal) }, onRight: { model.setSpeed(.fastest) })
                    .help("Normal: medium reasoning. Fastest: non-thinking + batched actions")
                Spacer(minLength: 0)
            }
            controlsRow
            if model.jobsOpen {
                JobsDrawer(model: model)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            if model.drawerOpen {
                transcript
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(12)
        .frame(width: Self.width)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(hex: 0x111318, alpha: 0.94)))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Theme.hairlineStrong, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .animation(Theme.ease, value: model.drawerOpen)
        .animation(Theme.ease, value: model.jobsOpen)
        .preferredColorScheme(.dark)
        .onAppear { inputFocused = true }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Circle().fill(moodColor).frame(width: 7, height: 7).shadow(color: moodColor.opacity(0.8), radius: 4)
            Text(statusText)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
            Spacer(minLength: 4)
            JobsIcon(count: model.jobs.activeCount, active: model.jobsOpen) { model.jobsOpen.toggle() }
            SmallIcon(systemName: "text.bubble", active: model.drawerOpen, help: "Transcript") { model.drawerOpen.toggle() }
            SmallIcon(systemName: "gearshape", active: false, help: "Settings") {
                model.controlsOpen = false
                openSettings()
            }
        }
    }

    private var commandField: some View {
        HStack(spacing: 6) {
            TextField("", text: $draft, prompt: Text(model.mode == .guide ? "Ask how to do something…" : "Speak or type a command…")
                .foregroundColor(Theme.textMuted))
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.textPrimary)
                .focused($inputFocused)
                .onSubmit(send)
            Button(action: send) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(draft.isEmpty ? Theme.textMuted : Color.black)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(draft.isEmpty ? Color.white.opacity(0.06) : Color.white.opacity(0.9)))
            }
            .buttonStyle(.plain)
            .disabled(draft.isEmpty)
            .help("Send (Return)")
        }
        .padding(.leading, 11)
        .padding(.trailing, 5)
        .frame(height: 34)
        .background(Capsule().fill(Color.white.opacity(inputFocused ? 0.07 : 0.045)))
        .overlay(Capsule().strokeBorder(inputFocused ? Color.white.opacity(0.22) : Theme.hairline, lineWidth: 1))
    }

    private var controlsRow: some View {
        HStack(spacing: 4) {
            PillIconButton(systemName: settings.ttsEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill",
                           active: !settings.ttsEnabled,
                           help: settings.ttsEnabled ? "Voice responses on — click to mute" : "Voice responses off — click to enable") {
                model.setTTSEnabled(!settings.ttsEnabled)
            }
            PillIconButton(systemName: model.micMuted ? "mic.slash" : (settings.pttEnabled ? "mic.badge.plus" : "mic"),
                           active: model.micMuted, help: settings.pttEnabled ? "Push-to-talk: hold Fn" : "Mute / unmute microphone") {
                model.toggleMute()
            }
            PillIconButton(systemName: "hand.raised.fill", active: false,
                           help: "Interrupt: stop speaking and stop the current action (Esc silences speech)") {
                model.interruptEverything()
            }
            .disabled(!model.sessionState.isActive && !model.assistantSpeaking)
            PillIconButton(systemName: model.sessionState == .pausedUserTakeover ? "play" : "pause",
                           active: model.sessionState == .pausedUserTakeover, help: "Pause / resume") {
                model.togglePause()
            }
            .disabled(!model.sessionState.isActive)
            if model.displays.count > 1 { displayMenu }
            Spacer(minLength: 0)
            sessionButton
        }
    }

    private var sessionButton: some View {
        let active = model.sessionState.isActive
        return Button {
            if active { model.stopButton() } else { model.startSession(trigger: .orb) }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: active ? "stop.fill" : "power").font(.system(size: 10, weight: .semibold))
                Text(active ? "End" : "Start").font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(active ? Theme.dangerText : Theme.textPrimary)
            .padding(.horizontal, 11)
            .frame(height: 28)
            .background(Capsule().fill(active ? Theme.dangerSoft : Color.white.opacity(0.08)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(active ? "End session (Esc × 2)" : "Start a session (\(settings.hotkey.displayString))")
    }

    private var displayMenu: some View {
        Menu {
            ForEach(model.displays) { display in
                Button {
                    model.selectDisplay(display.id)
                } label: {
                    if display.id == model.selectedDisplayID {
                        Label(display.name, systemImage: "checkmark")
                    } else {
                        Text(display.name)
                    }
                }
            }
        } label: {
            Image(systemName: "display")
                .font(.system(size: 13))
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 32, height: 32)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Capture display: \(model.selectedDisplay?.name ?? "—")")
    }

    private var transcript: some View {
        VStack(spacing: 0) {
            if let pinned = model.pinnedTurnEnd {
                let style = TurnEndNoticeChip.style(status: pinned.status, reason: pinned.reason, severity: pinned.severity)
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: style.symbol)
                        .foregroundStyle(style.tint)
                        .font(.system(size: 11))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(pinned.text).foregroundStyle(Theme.textPrimary)
                        if let hint = pinned.hint { Text(hint).foregroundStyle(Theme.textSecondary) }
                    }
                    .font(.system(size: 11.5))
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(style.tint.opacity(0.10))
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        if model.transcript.isEmpty {
                            Text(model.sessionState.isActive ? "Listening locally. Speak or type a command." : "No conversation yet.")
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.textMuted)
                        }
                        ForEach(model.transcript) { entry in TranscriptRow(entry: entry).id(entry.id) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                }
                .frame(height: 210)
                .onAppear { if let last = model.transcript.last { proxy.scrollTo(last.id, anchor: .bottom) } }
                .onChange(of: model.transcript.count) { _, _ in
                    if let last = model.transcript.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
            HStack {
                Text(model.telemetry.tokensLine)
                Spacer(minLength: 6)
                Text(model.telemetry.costLine)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .font(.system(size: 10.5, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(Theme.textMuted)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(Theme.surface0)
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.03)))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.hairline, lineWidth: 1))
    }

    private var statusText: String {
        if model.assistantSpeaking { return "Speaking · click the orb or press Esc to stop" }
        if let activity = model.currentActivity { return activity }
        guard model.sessionState.isActive else { return model.connection == .connected ? "Standby · ready" : "Standby · \(model.daemonStatus)" }
        return "\(model.sessionState.label) · \(model.mode == .act ? "Act" : "Guide")"
    }

    private var moodColor: Color {
        let style = OrbStyle.of(model.orbMood)
        return style.a.mix(style.b, 0.35).color()
    }

    private func send() {
        let text = draft
        draft = ""
        model.sendText(text)
    }
}

private struct SmallIcon: View {
    let systemName: String
    let active: Bool
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11.5))
                .foregroundStyle(active || hovering ? Theme.textPrimary : Theme.textSecondary)
                .frame(width: 24, height: 24)
                .background(Circle().fill(active ? Theme.surface3 : (hovering ? Color.white.opacity(0.08) : .clear)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

/// The whisper pill beside the orb: v1.4 accents (source pill, notice chips) above brief notices / the live caption.
struct OrbCaptionView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 6) {
            if !model.orbAccents.isEmpty {
                OrbAccentRow(accents: model.orbAccents)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
            if let notice = model.notice {
                Text(notice)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(Capsule().fill(Theme.chromeSolid))
                    .overlay(Capsule().strokeBorder(Theme.hairlineStrong, lineWidth: 1))
                    .fixedSize()
            } else if model.voiceCaption.isVisible {
                VoiceCaptionChip(caption: model.voiceCaption, level: model.localMicLevel,
                                 onDismiss: model.voiceCaption.isTurnEndNotice ? { model.dismissTurnEnd() } : nil)
            }
        }
        .padding(6) // shadow room; the panel is sized to fit
        .animation(Theme.ease, value: model.orbAccents)
        .preferredColorScheme(.dark)
    }

    static func isVisible(_ model: AppModel) -> Bool {
        model.notice != nil || model.voiceCaption.isVisible || !model.orbAccents.isEmpty
    }
}

/// "Hermes Task" / "Hermes Cron · Autonomous" source pill plus up to two amber / red notice chips.
struct OrbAccentRow: View {
    let accents: OrbAccents

    var body: some View {
        HStack(spacing: 6) {
            if let badge = accents.sourceBadge { HermesSourcePill(text: badge) }
            ForEach(Array(accents.chips.prefix(2).enumerated()), id: \.offset) { _, chip in NoticeChip(chip: chip) }
        }
        .fixedSize()
    }
}

struct HermesSourcePill: View {
    let text: String

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(Theme.ok).frame(width: 6, height: 6).shadow(color: Theme.ok.opacity(0.9), radius: 3)
            Text(text).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.textPrimary)
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(Capsule().fill(Theme.chromeSolid))
        .overlay(Capsule().strokeBorder(LinearGradient(colors: [Theme.ok, Theme.hermesGold], startPoint: .leading, endPoint: .trailing)
                                            .opacity(0.75), lineWidth: 1))
        .shadow(color: .black.opacity(0.4), radius: 8, y: 4)
        .accessibilityLabel(text)
    }
}

struct NoticeChip: View {
    let chip: OrbAccents.Chip

    private var colors: (fill: Color, text: Color, symbol: String) {
        switch chip.tone {
        case .amber: return (Theme.guideSoft, Theme.guideText, chip.text.hasPrefix("On a call") ? "phone.fill" : "exclamationmark.circle")
        case .red: return (Theme.dangerSoft, Theme.dangerText, "hand.raised.fill")
        case .emerald: return (Theme.okSoft, Theme.ok, "checkmark.circle")
        }
    }

    var body: some View {
        let c = colors
        HStack(spacing: 5) {
            Image(systemName: c.symbol).font(.system(size: 10, weight: .semibold))
            Text(chip.text).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
        }
        .foregroundStyle(c.text)
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(ZStack { Capsule().fill(Theme.chromeSolid); Capsule().fill(c.fill) })
        .overlay(Capsule().strokeBorder(c.text.opacity(0.35), lineWidth: 1))
        .shadow(color: .black.opacity(0.4), radius: 8, y: 4)
        .accessibilityLabel(chip.text)
    }
}
