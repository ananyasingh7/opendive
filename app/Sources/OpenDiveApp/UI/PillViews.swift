// ABOUTME: Floating control pill and expandable transcript drawer (SPEC §7.2, mockup .floating-pill / .transcript-drawer).
// ABOUTME: Waveform, state label, text input, Act/Guide, Normal/Fastest, display picker, mic, drawer, pause, stop.

import OpenDiveCore
import SwiftUI

struct PillDockView: View {
    @ObservedObject var model: AppModel
    var grip: PillGripActions?
    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(spacing: 10) {
            if model.drawerOpen {
                TranscriptDrawerView(model: model)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let notice = model.notice {
                Text(notice)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 9).fill(Theme.chromeSolid))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.hairlineStrong, lineWidth: 1))
                    .transition(.opacity)
            }
            if model.voiceCaption.isVisible {
                VoiceCaptionChip(caption: model.voiceCaption, level: model.localMicLevel)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            FloatingPillView(model: model, inputFocused: $inputFocused, grip: grip)
        }
        .padding(.horizontal, 24)
        .padding(.top, 12)
        .padding(.bottom, 24) // shadow room
        .animation(Theme.ease, value: model.drawerOpen)
        .animation(Theme.ease, value: model.notice)
        .animation(Theme.ease, value: model.voiceCaption.isVisible)
        .preferredColorScheme(.dark)
    }
}

struct FloatingPillView: View {
    @ObservedObject var model: AppModel
    var inputFocused: FocusState<Bool>.Binding
    var grip: PillGripActions?
    @State private var draft = ""

    var body: some View {
        HStack(spacing: 8) {
            PillGripHandle(actions: grip)
                .frame(width: 10, height: 20)
            Waveform(level: model.level, state: model.sessionState, mode: model.mode, muted: model.micMuted)
            HStack(spacing: 5) {
                if model.isWorking {
                    // Unmistakable "working" signal: spinning while THINKING/ACTING (live test: "didn't know it was working").
                    ProgressView().controlSize(.mini).tint(Theme.act)
                }
                Text(model.pillStatusLabel)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(model.isWorking ? Theme.textPrimary : Theme.textSecondary)
            }
            .frame(minWidth: 62, alignment: .leading)

            TextField("", text: $draft, prompt: Text(placeholder).foregroundColor(Theme.textMuted))
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.textPrimary)
                .focused(inputFocused)
                .padding(.horizontal, 10)
                .frame(width: 224, height: 32)
                .background(Capsule().fill(Color.white.opacity(inputFocused.wrappedValue ? 0.07 : 0.04)))
                .overlay(Capsule().strokeBorder(inputFocused.wrappedValue ? Color.white.opacity(0.22) : Theme.hairline, lineWidth: 1))
                .onSubmit {
                    model.sendText(draft)
                    draft = ""
                }

            SegmentedPair(
                left: ("Act", model.mode == .act), right: ("Guide", model.mode == .guide),
                rightActiveFill: Theme.guideSoft, rightActiveText: Theme.guideText,
                onLeft: { model.setMode(.act) }, onRight: { model.setMode(.guide) })
                .help("Act mode controls input; Guide mode annotates only")

            SegmentedPair(
                left: ("Normal", model.speed == .normal), right: ("Fastest", model.speed == .fastest),
                rightActiveFill: Theme.actSoft, rightActiveText: Theme.actText,
                onLeft: { model.setSpeed(.normal) }, onRight: { model.setSpeed(.fastest) })
                .help("Normal: medium reasoning. Fastest: non-thinking + batched actions")

            if model.displays.count > 1 {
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

            Rectangle().fill(Theme.hairline).frame(width: 1, height: 20)

            PillIconButton(systemName: model.micMuted ? "mic.slash" : (model.settings.pttEnabled ? "mic.badge.plus" : "mic"),
                           active: model.micMuted, help: model.settings.pttEnabled ? "Push-to-talk: hold Fn" : "Mute / unmute microphone") {
                model.toggleMute()
            }
            PillIconButton(systemName: "text.bubble", active: model.drawerOpen, help: "Toggle transcript drawer") {
                model.drawerOpen.toggle()
            }
            PillIconButton(systemName: model.sessionState == .pausedUserTakeover ? "play" : "pause",
                           active: model.sessionState == .pausedUserTakeover, help: "Pause / resume") {
                model.togglePause()
            }
            PillIconButton(systemName: "stop.fill", active: false, help: "End session (Esc × 2)", kind: .stop) {
                model.stopButton()
            }
        }
        .padding(.leading, 6)
        .padding(.trailing, 8)
        .frame(height: 48)
        .background(Capsule().fill(Theme.chrome))
        .overlay(Capsule().strokeBorder(Theme.hairlineStrong, lineWidth: 1))
        .shadow(color: .black.opacity(0.6), radius: 23, y: 18)
        .fixedSize()
    }

    private var placeholder: String {
        if model.mode == .guide { return "Ask how to do something…" }
        return "Speak or type a command…"
    }
}

struct SegmentedPair: View {
    let left: (String, Bool)
    let right: (String, Bool)
    let rightActiveFill: Color
    let rightActiveText: Color
    let onLeft: () -> Void
    let onRight: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            segment(left.0, active: left.1, fill: Theme.surface3, text: Theme.textPrimary, action: onLeft)
            segment(right.0, active: right.1, fill: rightActiveFill, text: rightActiveText, action: onRight)
        }
        .padding(2)
        .frame(height: 28)
        .background(Capsule().fill(Theme.surface0))
        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
    }

    private func segment(_ title: String, active: Bool, fill: Color, text: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(active ? text : Theme.textMuted)
                .padding(.horizontal, 9)
                .frame(maxHeight: .infinity)
                .background(Capsule().fill(active ? fill : .clear))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .animation(Theme.quick, value: active)
    }
}

struct PillIconButton: View {
    enum Kind { case normal, stop }

    let systemName: String
    let active: Bool
    let help: String
    var kind: Kind = .normal
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: kind == .stop ? 11 : 13, weight: .regular))
                .foregroundStyle(foreground)
                .frame(width: 32, height: 32)
                .background(Circle().fill(background))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(Theme.quick, value: hovering)
        .help(help)
    }

    private var foreground: Color {
        switch kind {
        case .stop: return hovering ? .white : Theme.dangerText
        case .normal: return hovering || active ? Theme.textPrimary : Theme.textSecondary
        }
    }

    private var background: Color {
        switch kind {
        case .stop: return hovering ? Theme.danger : Theme.dangerSoft
        case .normal: return active ? Theme.surface3 : (hovering ? Color.white.opacity(0.08) : .clear)
        }
    }
}

/// Five-bar live waveform (mockup .waveform). Driven by daemon `audio.level` or local mic RMS.
struct Waveform: View {
    let level: Float
    let state: SessionState
    let mode: SessionMode
    let muted: Bool

    private var color: Color {
        switch state {
        case .guiding: return Theme.guide
        case .acting, .thinking: return Theme.act
        case .pausedUserTakeover, .idle: return Theme.textMuted
        case .countdownBuffer, .awaitingConfirmation: return Theme.danger
        case .listening: return mode == .guide ? Theme.guide : Theme.listen
        }
    }

    private var animated: Bool {
        !muted && [.listening, .thinking, .acting, .guiding].contains(state)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animated)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2.5) {
                ForEach(0..<5, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(color)
                        .frame(width: 2.5, height: barHeight(index: i, time: t))
                }
            }
            .frame(height: 24)
            .padding(.horizontal, 6)
        }
        .animation(Theme.ease, value: state)
    }

    private func barHeight(index: Int, time: TimeInterval) -> CGFloat {
        guard animated else { return 4 }
        let wave = (sin(time * 6.25 + Double(index) * 1.1) * 0.5 + 0.5)
        // Idle shimmer when quiet; real amplitude when the user (or TTS) is speaking.
        let amplitude = state == .listening ? max(0.25, Double(level)) * 18 : 14
        return 4 + CGFloat(wave * amplitude)
    }
}

// MARK: - Voice caption

/// Crisp status chip right above the pill confirming what OpenDive heard (SPEC §7.2 voice feedback).
struct VoiceCaptionChip: View {
    let caption: VoiceCaption
    let level: Float

    private var isWorking: Bool {
        if case .working = caption { return true }
        return false
    }

    private var tint: Color {
        switch caption {
        case .listening: return Theme.listen
        case .transcribing, .working: return Theme.act
        case .heard: return Theme.userText
        case .muted, .modelsNotReady, .hidden: return Theme.textMuted
        case .noInput, .micUnavailable: return Theme.dangerText
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            leading
            content
                .lineLimit(1)
                // Partial transcripts keep their newest words; working status keeps its leading label.
                .truncationMode(isWorking ? .tail : .head)
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .frame(maxWidth: 560)
        .background(Capsule().fill(Theme.chromeSolid))
        .overlay(Capsule().strokeBorder(tint.opacity(0.45), lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 12, y: 6)
        .fixedSize()
        .animation(Theme.quick, value: caption)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var leading: some View {
        switch caption {
        case .listening:
            CaptionLevelBars(level: level, color: tint)
        case .transcribing, .working:
            ProgressView().controlSize(.mini).tint(tint)
        case .heard:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(tint).font(.system(size: 12))
        case .muted:
            Image(systemName: "mic.slash").foregroundStyle(tint).font(.system(size: 12))
        case .modelsNotReady:
            Image(systemName: "arrow.down.circle").foregroundStyle(tint).font(.system(size: 12))
        case .noInput, .micUnavailable:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(tint).font(.system(size: 11))
        case .hidden:
            EmptyView()
        }
    }

    @ViewBuilder private var content: some View {
        switch caption {
        case .listening:
            Text("Listening…").font(.system(size: 12.5, weight: .medium)).foregroundStyle(Theme.textPrimary)
        case .transcribing(let partial):
            if partial.isEmpty {
                Text("Transcribing…").font(.system(size: 12.5, weight: .medium)).foregroundStyle(Theme.textPrimary)
            } else {
                (Text("Transcribing  ").foregroundColor(Theme.textMuted) + Text(partial).foregroundColor(Theme.textSecondary))
                    .font(.system(size: 12.5))
            }
        case .heard(let text):
            (Text("Heard  ").foregroundColor(Theme.textMuted).fontWeight(.medium)
                + Text("\u{201C}\(text)\u{201D}").foregroundColor(Theme.textPrimary))
                .font(.system(size: 12.5))
        case .working(let status, let heard):
            if let heard {
                (Text(status).foregroundColor(Theme.textPrimary).fontWeight(.medium)
                    + Text("   \u{201C}\(heard)\u{201D}").foregroundColor(Theme.textSecondary))
                    .font(.system(size: 12.5))
            } else {
                Text(status).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Theme.textPrimary)
            }
        case .muted:
            Text("Mic muted").font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
        case .noInput:
            Text("No mic signal — check the input device in Sound settings").font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
        case .modelsNotReady(let detail), .micUnavailable(let detail):
            Text(detail).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
        case .hidden:
            EmptyView()
        }
    }
}

/// Small live meter inside the caption chip, driven by the local mic level.
struct CaptionLevelBars: View {
    let level: Float
    let color: Color

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(0..<4, id: \.self) { i in
                let weight: [CGFloat] = [0.55, 1, 0.8, 0.45]
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(color)
                    .frame(width: 2.5, height: 3 + CGFloat(level) * 11 * weight[i])
            }
        }
        .frame(height: 14)
        .animation(.linear(duration: 0.08), value: level)
    }
}

// MARK: - Transcript drawer

struct TranscriptDrawerView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                HStack(spacing: 4) {
                    Text("Session transcript ·").foregroundStyle(Theme.textSecondary)
                    Text(model.settings.model).font(.system(size: 12, design: .monospaced)).foregroundStyle(Theme.textPrimary)
                }
                Spacer()
                Text(model.settings.localTextLog ? "Full debug log on" : "Ephemeral RAM only").foregroundStyle(Theme.textMuted)
            }
            .font(.system(size: 12))
            .padding(.horizontal, 14)
            .frame(height: 36)
            Divider().overlay(Theme.hairline)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if model.transcript.isEmpty {
                            Text(model.sessionState.isActive ? "Listening locally. Speak a command or type below." : "Start a session with ⌥ Space.")
                                .font(.system(size: 12.5))
                                .foregroundStyle(Theme.textMuted)
                        }
                        ForEach(model.transcript) { entry in
                            TranscriptRow(entry: entry).id(entry.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                }
                .frame(height: 220)
                .onChange(of: model.transcript.last?.text) { _, _ in
                    if let last = model.transcript.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
                .onChange(of: model.transcript.count) { _, _ in
                    if let last = model.transcript.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }

            HStack {
                Text(model.telemetry.tokensLine)
                Spacer()
                Text(model.telemetry.costLine)
            }
            .font(.system(size: 11, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(Theme.textMuted)
            .padding(.horizontal, 14)
            .frame(height: 32)
            .background(Theme.surface0)
        }
        .frame(width: 660)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(hex: 0x14161A, alpha: 0.94)))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.hairlineStrong, lineWidth: 1))
        .shadow(color: .black.opacity(0.58), radius: 27, y: 22)
    }
}

struct TranscriptRow: View {
    let entry: TranscriptEntry

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private var who: String {
        switch entry.role {
        case .user: return "You"
        case .assistant: return "OpenDive"
        case .tool: return "Action"
        case .safety: return "Safety"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(who)
                Text("·")
                Text(Self.timeFormatter.string(from: entry.time)).font(.system(size: 11, design: .monospaced)).monospacedDigit()
            }
            .font(.system(size: 11))
            .foregroundStyle(entry.role == .safety ? Theme.dangerText : Theme.textMuted)

            if !entry.text.isEmpty {
                Text(entry.text)
                    .font(.system(size: 12.5))
                    .foregroundStyle(entry.role == .user ? Theme.userText : Theme.textPrimary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let tool = entry.toolSummary, !tool.isEmpty {
                Text(tool)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(2)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Theme.surface2))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.hairline, lineWidth: 1))
            }
        }
    }
}
