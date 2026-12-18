// ABOUTME: Matte graphite design tokens mirrored from mockups/index.html (:root variables) for SwiftUI.
// ABOUTME: 4pt spacing grid, three text roles, quiet semantic accents, and shared control styles.

import OpenDiveCore
import SwiftUI

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: alpha)
    }
}

enum Theme {
    // Neutral ramp
    static let stage = Color(hex: 0x0C0D0F)
    static let surface0 = Color(hex: 0x131417)
    static let surface1 = Color(hex: 0x1A1C20)
    static let surface2 = Color(hex: 0x22252B)
    static let surface3 = Color(hex: 0x2B2F37)
    static let hairline = Color.white.opacity(0.08)
    static let hairlineStrong = Color.white.opacity(0.14)
    /// Floating chrome: rgba(22, 24, 29, 0.94)
    static let chrome = Color(hex: 0x16181D, alpha: 0.94)
    static let chromeSolid = Color(hex: 0x16181D, alpha: 0.97)

    // Text roles
    static let textPrimary = Color(hex: 0xF3F4F6)
    static let textSecondary = Color(hex: 0xA1A7B3)
    static let textMuted = Color(hex: 0x6E7482)

    // Accents
    static let act = Color(hex: 0x3B82F6)
    static let actSoft = Color(hex: 0x3B82F6, alpha: 0.16)
    static let actText = Color(hex: 0x93C5FD)
    static let listen = Color(hex: 0x06B6D4)
    static let guide = Color(hex: 0xD97706)
    static let guideSoft = Color(hex: 0xD97706, alpha: 0.16)
    static let guideText = Color(hex: 0xFCD34D)
    static let ok = Color(hex: 0x10B981)
    static let okSoft = Color(hex: 0x10B981, alpha: 0.15)
    /// Hermes background-job accent (emerald → gold, mockups/hermes-v003.html).
    static let hermesGold = Color(hex: 0xF5B83D)
    static let danger = Color(hex: 0xEF4444)
    static let dangerSoft = Color(hex: 0xEF4444, alpha: 0.15)
    static let dangerText = Color(hex: 0xF87171)
    static let userText = Color(hex: 0xDBEAFE)

    // Type
    static let body = Font.system(size: 13)
    static let small = Font.system(size: 12)
    static let caption = Font.system(size: 11.5)
    static let micro = Font.system(size: 11)
    static let mono = Font.system(size: 11, design: .monospaced)
    static let monoSmall = Font.system(size: 10.5, design: .monospaced)

    // Motion: cubic-bezier(0.2, 0.8, 0.2, 1)
    static let ease = Animation.timingCurve(0.2, 0.8, 0.2, 1, duration: 0.18)
    static let quick = Animation.timingCurve(0.2, 0.8, 0.2, 1, duration: 0.12)

    static func accent(_ accent: StateAccent) -> Color {
        switch accent {
        case .muted: return textMuted
        case .listen: return listen
        case .act: return act
        case .guide, .paused: return guide
        case .confirm: return danger
        }
    }

    static func annotationColor(_ c: AnnotationColor) -> Color {
        switch c {
        case .amber: return guide
        case .blue: return act
        case .danger: return danger
        }
    }
}

// MARK: - Controls

enum ButtonKind { case standard, primary, accent, danger, ghost }

struct GraphiteButtonStyle: ButtonStyle {
    var kind: ButtonKind = .standard
    var height: CGFloat = 28

    func makeBody(configuration: Configuration) -> some View {
        GraphiteButtonBody(configuration: configuration, kind: kind, height: height)
    }

    private struct GraphiteButtonBody: View {
        let configuration: Configuration
        let kind: ButtonKind
        let height: CGFloat
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(foreground)
                .padding(.horizontal, 12)
                .frame(height: height)
                .background(RoundedRectangle(cornerRadius: 7).fill(background))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(border, lineWidth: 1))
                .scaleEffect(configuration.isPressed ? 0.98 : 1)
                .opacity(isEnabled ? 1 : 0.45)
                .onHover { hovering = $0 }
                .animation(Theme.quick, value: hovering)
                .contentShape(Rectangle())
        }

        private var foreground: Color {
            switch kind {
            case .primary: return Color(hex: 0x111215)
            case .accent, .danger: return .white
            case .ghost: return hovering ? Theme.textPrimary : Theme.textSecondary
            case .standard: return Theme.textPrimary
            }
        }

        private var background: Color {
            switch kind {
            case .standard: return hovering ? Theme.surface3 : Theme.surface2
            case .primary: return hovering ? Color(hex: 0xE2E5EA) : Theme.textPrimary
            case .accent: return hovering ? Color(hex: 0x2563EB) : Theme.act
            case .danger: return hovering ? Color(hex: 0xDC2626) : Theme.danger
            case .ghost: return hovering ? Color.white.opacity(0.06) : .clear
            }
        }

        private var border: Color {
            kind == .standard ? Theme.hairlineStrong : .clear
        }
    }
}

extension ButtonStyle where Self == GraphiteButtonStyle {
    static var graphite: GraphiteButtonStyle { GraphiteButtonStyle() }
    static func graphite(_ kind: ButtonKind, height: CGFloat = 28) -> GraphiteButtonStyle {
        GraphiteButtonStyle(kind: kind, height: height)
    }
}

/// Keycap glyph (mockup `kbd`).
struct Keycap: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 5).fill(Theme.surface2))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.hairlineStrong, lineWidth: 1))
    }
}

/// Graphite on/off switch (mockup `.switch`).
struct GraphiteToggle: View {
    @Binding var isOn: Bool
    var body: some View {
        Button { isOn.toggle() } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule().fill(isOn ? Theme.act : Theme.surface3)
                    .overlay(Capsule().strokeBorder(isOn ? .clear : Theme.hairlineStrong, lineWidth: 1))
                Circle().fill(Theme.textPrimary).frame(width: 14, height: 14).padding(3)
            }
            .frame(width: 36, height: 20)
            .animation(Theme.quick, value: isOn)
        }
        .buttonStyle(.plain)
        .accessibilityValue(isOn ? "On" : "Off")
    }
}

/// Graphite text field (mockup `.input-field`).
struct GraphiteFieldStyle: ViewModifier {
    var mono = true
    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .font(mono ? .system(size: 11.5, design: .monospaced) : .system(size: 12.5))
            .foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 7).fill(Theme.surface1))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.hairlineStrong, lineWidth: 1))
    }
}

extension View {
    func graphiteField(mono: Bool = true) -> some View { modifier(GraphiteFieldStyle(mono: mono)) }
}

/// The OpenDive mark: `M12 3l8 16-8-4-8 4z` from the mockup, in a 24-unit box.
struct OpenDiveMark: Shape {
    func path(in rect: CGRect) -> Path {
        let s = min(rect.width, rect.height) / 24
        let ox = rect.midX - 12 * s
        let oy = rect.midY - 12 * s
        var p = Path()
        p.move(to: CGPoint(x: ox + 12 * s, y: oy + 3 * s))
        p.addLine(to: CGPoint(x: ox + 20 * s, y: oy + 19 * s))
        p.addLine(to: CGPoint(x: ox + 12 * s, y: oy + 15 * s))
        p.addLine(to: CGPoint(x: ox + 4 * s, y: oy + 19 * s))
        p.closeSubpath()
        return p
    }
}
