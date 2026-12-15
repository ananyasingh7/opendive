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
