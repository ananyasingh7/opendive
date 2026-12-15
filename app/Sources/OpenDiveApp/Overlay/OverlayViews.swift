// ABOUTME: SwiftUI rendering for the overlay: edge glow, spotlight, highlights, arrows, callouts, diagrams, sketches,
// ABOUTME: AI cursor with "OpenDive" tag, and click ripples. Styling follows mockups/index.html (.ann-*, .ai-cursor).

import OpenDiveCore
import SwiftUI

struct OverlayRootView: View {
    @ObservedObject var model: OverlayModel
    let displayID: CGDirectDisplayID

    var body: some View {
        GeometryReader { _ in
            if model.displayID == displayID {
                ZStack(alignment: .topLeading) {
                    if model.annotations.hasSpotlight { SpotlightMask(model: model).transition(.opacity) }
                    ForEach(model.annotations.items) { item in
                        AnnotationView(annotation: item, mapper: model.mapper)
                            .transition(.scale(scale: 0.96).combined(with: .opacity))
                    }
                    ForEach(model.ripples) { RippleView(ripple: $0) }
                    if model.cursorVisible, let point = model.cursorPoint {
                        AICursor()
                            .offset(x: point.x - 4, y: point.y - 3)
                            .animation(.linear(duration: model.fastest ? 0.012 : 0.016), value: point)
                            .transition(.opacity)
                    }
                    EdgeGlow(color: model.glowColor, visible: model.glowVisible)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .animation(Theme.ease, value: model.sessionState)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

// MARK: - Edge glow

struct EdgeGlow: View {
    let color: Color
    let visible: Bool

    /// Inset glow approximated by thin concentric strokes fading inward (mockup: 2px border + inset 24px glow).
    private static let glowLayers: [(inset: CGFloat, opacity: Double)] = [
        (2, 0.14), (5, 0.09), (8, 0.06), (12, 0.035), (17, 0.018),
    ]

    var body: some View {
        ZStack {
            ForEach(Array(Self.glowLayers.enumerated()), id: \.offset) { _, layer in
                Rectangle()
                    .inset(by: layer.inset)
                    .stroke(color.opacity(layer.opacity), lineWidth: 4)
            }
            Rectangle().strokeBorder(color.opacity(0.75), lineWidth: 2)
        }
        .opacity(visible ? 1 : 0)
        .animation(.timingCurve(0.2, 0.8, 0.2, 1, duration: 0.22), value: color)
        .animation(.timingCurve(0.2, 0.8, 0.2, 1, duration: 0.22), value: visible)
    }
}

// MARK: - Spotlight

struct SpotlightMask: View {
    @ObservedObject var model: OverlayModel

    var body: some View {
        let holes: [CGRect] = model.annotations.items.compactMap {
            guard case .highlight(let h) = $0.content, h.shape == .spotlight else { return nil }
            return model.mapper.localRect(h.bounds)?.insetBy(dx: -8, dy: -8)
        }
        Canvas { context, size in
            var path = Path(CGRect(origin: .zero, size: size))
            for hole in holes { path.addRoundedRect(in: hole, cornerSize: CGSize(width: 10, height: 10)) }
            context.fill(path, with: .color(Color(hex: 0x080A0E, alpha: 0.52)), style: FillStyle(eoFill: true))
        }
    }
}

// MARK: - Annotations

struct AnnotationView: View {
    let annotation: Annotation
    let mapper: CoordinateMapper

    var body: some View {
        switch annotation.content {
        case .highlight(let data): HighlightView(data: data, mapper: mapper)
        case .arrow(let data): ArrowView(data: data, mapper: mapper)
        case .callout(let data): CalloutView(data: data, mapper: mapper)
        case .diagram(let data): DiagramView(data: data, mapper: mapper)
        case .draw(let data): SketchView(data: data, mapper: mapper)
        }
    }
}

private struct LabelPill: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Theme.textPrimary)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 6).fill(Theme.surface1))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(color, lineWidth: 1))
            .fixedSize()
    }
}

struct HighlightView: View {
    let data: HighlightData
    let mapper: CoordinateMapper
    @State private var pulsing = false

    var body: some View {
        if let rect = mapper.localRect(data.bounds)?.insetBy(dx: -6, dy: -6) {
            let color = Theme.annotationColor(AnnotationColor(loose: data.color))
            let shape = HighlightShapeView(isCircle: data.shape == .circle)
            ZStack(alignment: .topLeading) {
                shape.fill(data.shape == .spotlight ? Color.clear : color.opacity(0.10))
                // Mockup: 1px dark outer ring keeps the highlight legible on light UIs.
                shape.stroke(Color.black.opacity(0.45), lineWidth: 1).padding(-1)
                shape.stroke(color, lineWidth: 2)
                    .padding(1)
                    .scaleEffect(pulsing ? 1.03 : 1)
                    .opacity(pulsing ? 0.7 : 1)
                if let label = data.label, !label.isEmpty {
                    LabelPill(text: label, color: color).offset(y: -26)
                }
            }
            .frame(width: rect.width, height: rect.height)
            .offset(x: rect.minX, y: rect.minY)
            .onAppear {
                guard data.pulse == true else { return }
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { pulsing = true }
            }
        }
    }
}

/// Rounded box (10pt radius) or ellipse for `shape: circle`.
struct HighlightShapeView: Shape {
    let isCircle: Bool
    func path(in rect: CGRect) -> Path {
        isCircle ? Ellipse().path(in: rect) : RoundedRectangle(cornerRadius: 10).path(in: rect)
    }
}

struct ArrowView: View {
    let data: ArrowData
    let mapper: CoordinateMapper

    var body: some View {
        if data.from.count == 2, data.to.count == 2 {
            let a = mapper.localPoint(nx: data.from[0], ny: data.from[1])
            let b = mapper.localPoint(nx: data.to[0], ny: data.to[1])
            let color = Theme.annotationColor(AnnotationColor(loose: data.color))
            // Gentle arc like the mockup's quadratic arrow: control point lifted above the midpoint.
            let control = CGPoint(x: (a.x + b.x) / 2, y: min(a.y, b.y) - 36)
            ZStack(alignment: .topLeading) {
                Canvas { context, _ in
                    var path = Path()
                    path.move(to: a)
                    path.addQuadCurve(to: b, control: control)
                    context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    context.fill(Self.arrowhead(tip: b, from: control), with: .color(color))
                }
                if let label = data.label, !label.isEmpty {
                    let mid = CGPoint(x: 0.25 * a.x + 0.5 * control.x + 0.25 * b.x, y: 0.25 * a.y + 0.5 * control.y + 0.25 * b.y)
                    LabelPill(text: label, color: color)
                        .position(x: mid.x, y: mid.y - 14)
                }
            }
        }
    }

    static func arrowhead(tip: CGPoint, from: CGPoint) -> Path {
        let angle = atan2(tip.y - from.y, tip.x - from.x)
        let length: CGFloat = 10, spread: CGFloat = .pi / 7
        var p = Path()
        p.move(to: tip)
        p.addLine(to: CGPoint(x: tip.x - length * cos(angle - spread), y: tip.y - length * sin(angle - spread)))
        p.addLine(to: CGPoint(x: tip.x - length * cos(angle + spread), y: tip.y - length * sin(angle + spread)))
        p.closeSubpath()
        return p
    }
}

struct CalloutView: View {
    let data: CalloutData
    let mapper: CoordinateMapper

    private var accent: Color {
        switch data.style ?? .info {
        case .info: return Theme.act
        case .step: return Theme.guide
        case .warning: return Theme.danger
        }
    }

    private var caption: String? {
        switch data.style ?? .info {
        case .info: return nil
        case .step: return "Step"
        case .warning: return "Warning"
        }
    }

    var body: some View {
        if data.pos.count == 2 {
            let p = mapper.localPoint(nx: data.pos[0], ny: data.pos[1])
            VStack(alignment: .leading, spacing: 2) {
                if let caption {
                    Text(caption).font(Theme.monoSmall).foregroundStyle(accent)
                }
                Text(data.text)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, 12)
            .padding(.trailing, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: 240, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 9).fill(Theme.chrome)
                    .overlay(alignment: .leading) {
                        UnevenRoundedRectangle(topLeadingRadius: 9, bottomLeadingRadius: 9).fill(accent).frame(width: 3)
                    }
            )
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.hairlineStrong, lineWidth: 1))
            .shadow(color: .black.opacity(0.48), radius: 14, y: 12)
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: 240, alignment: .leading)
            .offset(x: p.x, y: p.y)
        }
    }
}

struct DiagramView: View {
    let data: DiagramData
    let mapper: CoordinateMapper

    var body: some View {
        if data.pos.count == 2 {
            let p = mapper.localPoint(nx: data.pos[0], ny: data.pos[1])
            let nodes = data.orderedNodes
            VStack(alignment: .leading, spacing: 8) {
                if let title = data.title, !title.isEmpty {
                    Text(title).font(.system(size: 11)).foregroundStyle(Theme.textMuted)
                }
                HStack(spacing: 8) {
                    ForEach(Array(nodes.enumerated()), id: \.element.id) { index, node in
                        if index > 0 {
                            let label = data.edgeLabel(from: nodes[index - 1].id, to: node.id)
                            VStack(spacing: 0) {
                                if let label { Text(label).font(.system(size: 10)).foregroundStyle(Theme.textMuted) }
                                Image(systemName: "arrow.right").font(.system(size: 10, weight: .medium)).foregroundStyle(Theme.textMuted)
                            }
                        }
                        Text(node.label)
                            .font(.system(size: 11.5))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 7).fill(node.highlight == true ? Theme.guideSoft : Theme.surface2))
                            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(node.highlight == true ? Theme.guide : Theme.hairlineStrong, lineWidth: 1))
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: 0x14161A, alpha: 0.94)))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.hairlineStrong, lineWidth: 1))
            .shadow(color: .black.opacity(0.52), radius: 18, y: 16)
            .fixedSize()
            .offset(x: p.x, y: p.y)
        }
    }
}

struct SketchView: View {
    let data: DrawData
    let mapper: CoordinateMapper

    var body: some View {
        Canvas { context, _ in
            for stroke in data.strokes {
                let control = stroke.points.compactMap { pt -> CGPoint? in
                    pt.count == 2 ? mapper.localPoint(nx: pt[0], ny: pt[1]) : nil
                }
                guard control.count >= 2 else { continue }
                let smooth = CatmullRom.interpolate(control, segmentsPerSpan: 10)
                var path = Path()
                path.addLines(smooth)
                let color = Theme.annotationColor(AnnotationColor(loose: stroke.color))
                context.stroke(path, with: .color(color.opacity(0.9)),
                               style: StrokeStyle(lineWidth: CGFloat(stroke.width ?? 2.2), lineCap: .round, lineJoin: .round))
            }
        }
    }
}

// MARK: - Cursor & ripples

struct AICursor: View {
    var body: some View {
        ZStack(alignment: .topLeading) {
            CursorGlyph()
                .fill(Color.white)
                .overlay(CursorGlyph().stroke(Color(hex: 0x111215), lineWidth: 1.5))
                .frame(width: 20, height: 20)
                .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
            Text("OpenDive")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 5).fill(Theme.act))
                .shadow(color: .black.opacity(0.4), radius: 6, y: 4)
                .fixedSize()
                .offset(x: 14, y: 18)
        }
    }
}

/// Pointer glyph from the mockup: `M4 3l7.2 17 2.5-6.8L20.5 11 4 3z` in a 24-unit box.
struct CursorGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        let s = rect.width / 24
        var p = Path()
        p.move(to: CGPoint(x: 4 * s, y: 3 * s))
        p.addLine(to: CGPoint(x: 11.2 * s, y: 20 * s))
        p.addLine(to: CGPoint(x: 13.7 * s, y: 13.2 * s))
        p.addLine(to: CGPoint(x: 20.5 * s, y: 11 * s))
        p.closeSubpath()
        return p
    }
}

struct RippleView: View {
    let ripple: Ripple
    @State private var expanded = false

    var body: some View {
        ZStack {
            ring(delay: 0)
            if ripple.double { ring(delay: 0.09) }
        }
        .position(ripple.point)
        .onAppear { expanded = true }
    }

    private func ring(delay: Double) -> some View {
        Circle()
            .strokeBorder(ripple.color, lineWidth: 2)
            .frame(width: 36, height: 36)
            .scaleEffect(expanded ? 1.8 : 0.3)
            .opacity(expanded ? 0 : 0.95)
            .animation(.timingCurve(0.2, 0.8, 0.2, 1, duration: 0.46).delay(delay), value: expanded)
    }
}
