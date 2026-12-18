// ABOUTME: Shared HUD building blocks used by the orb controls and caption: segmented pairs, icon buttons, the voice caption
// ABOUTME: chip, and transcript rows (SPEC §7.2). The floating pill itself was replaced by the orb in v0.0.2.

import OpenDiveCore
import SwiftUI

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

// MARK: - Voice caption

/// Crisp status chip right above the pill confirming what OpenDive heard (SPEC §7.2 voice feedback).
struct VoiceCaptionChip: View {
    let caption: VoiceCaption
    let level: Float
    /// Dismiss button for turn-end notices (nil hides it).
    var onDismiss: (() -> Void)?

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
        case .needsYou, .stopped: return TurnEndNoticeChip.tint(caption.turnEndSeverity ?? .info)
        case .backendDown: return Theme.dangerText
        case .micPaused: return Theme.guideText
        }
    }

    var body: some View {
        if caption.isTurnEndNotice {
            TurnEndNoticeChip(caption: caption, onDismiss: onDismiss)
        } else {
            liveChip
        }
    }

    private var liveChip: some View {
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
        case .backendDown:
            ProgressView().controlSize(.mini).tint(tint)
        case .micPaused(let text):
            Image(systemName: text == MicPauseReason.otherMicActive.caption ? "phone.fill" : "mic.slash")
                .foregroundStyle(tint).font(.system(size: 11.5))
        case .hidden, .needsYou, .stopped:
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
        case .backendDown(let detail):
            Text(detail).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.textPrimary)
        case .micPaused(let detail):
            Text(detail).font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.textPrimary)
        case .hidden, .needsYou, .stopped:
            EmptyView()
        }
    }
}

/// Why the last turn ended: the model's question ("Needs your answer"), its reply when voice is off, or why it stopped.
/// Multi-line (a question must be readable in full), tinted by severity, with a dismiss button.
struct TurnEndNoticeChip: View {
    let caption: VoiceCaption
    var onDismiss: (() -> Void)?

    static let maxWidth: CGFloat = 400

    static func tint(_ severity: TurnEndSeverity) -> Color {
        switch severity {
        case .question: return Color(hex: 0xF59E0B)
        case .error: return Theme.dangerText
        case .stopped: return Color(hex: 0x94A3B8)
        case .info: return Theme.listen
        }
    }

    /// Title, SF Symbol and tint per turn-outcome status (v1.3), else per legacy severity.
    static func style(status: TurnOutcomePayload.Status?, reason: TurnEndReason, severity: TurnEndSeverity)
        -> (title: String, symbol: String, tint: Color) {
        switch status {
        case .needsInput?: return ("Needs your answer", "questionmark.bubble.fill", tint(.question))
        case .completed?: return ("Done", "checkmark.circle.fill", Color(hex: 0x4ADE80))
        case .partial?: return ("Partly done", "circle.lefthalf.filled", Color(hex: 0x60A5FA))
        case .blocked?: return ("Blocked", "hand.raised.fill", Color(hex: 0xFB923C))
        case .failed?: return ("Couldn't finish", "exclamationmark.octagon.fill", tint(.error))
        case .cancelled?: return ("Cancelled", "xmark.circle.fill", tint(.stopped))
        case .interrupted?: return ("Interrupted", "pause.circle.fill", tint(.stopped))
        case nil:
            switch severity {
            case .question: return ("Needs your answer", "questionmark.bubble.fill", tint(.question))
            case .error: return ("Couldn't finish", "exclamationmark.octagon.fill", tint(.error))
            case .stopped: return (reason == .bargeIn ? "Stopped" : "Stopped early", "pause.circle.fill", tint(.stopped))
            case .info: return ("OpenDive", "text.bubble.fill", tint(.info))
            }
        }
    }

    private var resolvedStyle: (title: String, symbol: String, tint: Color) {
        switch caption {
        case .stopped(let reason, _, _, let status):
            return Self.style(status: status, reason: reason, severity: caption.turnEndSeverity ?? .info)
        default:
            return Self.style(status: nil, reason: .needsInput, severity: caption.turnEndSeverity ?? .info)
        }
    }

    private var title: String { resolvedStyle.title }

    private var message: (text: String, hint: String?) {
        switch caption {
        case .needsYou(let text): return (text, nil)
        case .stopped(_, let text, let hint, _): return (text, hint)
        default: return ("", nil)
        }
    }

    var body: some View {
        let style = resolvedStyle
        let tint = style.tint
        let symbol = style.symbol
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: symbol).foregroundStyle(tint).font(.system(size: 13)).padding(.top, 1)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(tint)
                Text(message.text)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(5)
                    .fixedSize(horizontal: false, vertical: true)
                if let hint = message.hint {
                    Text(hint).font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary)
                }
            }
            .frame(maxWidth: Self.maxWidth - 70, alignment: .leading)
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Theme.textMuted)
                        .frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Dismiss")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 14).fill(Theme.chromeSolid))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(tint.opacity(0.55), lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 12, y: 6)
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(message.text) \(message.hint ?? "")")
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

// MARK: - Transcript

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

// MARK: - Hotkey conflict

/// Non-blocking warning that another app uses the same global shortcut, with a one-click switch to the default.
struct HotkeyConflictBanner: View {
    @ObservedObject var model: AppModel
    @ObservedObject var settings: SettingsStore
    var compact = false

    var body: some View {
        if let first = model.hotkeyConflicts.first {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color(hex: 0xF59E0B)).font(.system(size: 11))
                Text(first.warning + (model.hotkeyConflicts.count > 1 ? " (+\(model.hotkeyConflicts.count - 1) more)" : ""))
                    .font(.system(size: compact ? 11 : 11.5))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(compact ? 2 : 3)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if settings.hotkey != .default, model.defaultHotkeyIsFree {
                    Button("Switch to \(HotkeySpec.default.displayString.replacingOccurrences(of: " + ", with: ""))") {
                        model.switchToDefaultHotkey()
                    }
                    .buttonStyle(.graphite)
                    .fixedSize()
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 9).fill(Color(hex: 0xF59E0B, alpha: 0.10)))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color(hex: 0xF59E0B, alpha: 0.35), lineWidth: 1))
        }
    }
}
