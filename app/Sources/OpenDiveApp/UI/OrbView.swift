// ABOUTME: The floating 3D wireframe contour-ribbon orb: ~12 undulating luminous latitude ribbons projected from a deforming
// ABOUTME: sphere, dual-tone neon palettes per mood, additive bloom, audio-reactive motion. SwiftUI Canvas + TimelineView only.

import OpenDiveCore
import SwiftUI

/// Per-frame inputs, pulled (not observed) so the orb never re-renders the rest of the UI.
struct OrbFrameInput {
    var mood: OrbMood
    /// 0…1 meter level (mic while listening, TTS while speaking).
    var level: Float
    /// Monotonic counter: every change emits one pulse ring.
    var pulse: Int
    var hovering: Bool
    /// Voice responses are off: a small speaker-slash glyph sits on the rim so silence is never mistaken for a stall.
    var ttsMuted = false
    /// v1.4: running background Hermes jobs (emerald/gold ring outside the sphere while > 0).
    var activeJobs = 0
    /// Mean job progress 0…1; nil = indeterminate (the ring's arc sweeps around instead).
    var jobProgress: Double?
    /// A human just took over an autonomous run (8 s lockout): one red flash ring, then a faint red rim.
    var lockout = false
}

struct OrbRGB: Equatable {
    var r: Double, g: Double, b: Double

    func mix(_ o: OrbRGB, _ t: Double) -> OrbRGB {
        OrbRGB(r: r + (o.r - r) * t, g: g + (o.g - g) * t, b: b + (o.b - b) * t)
    }

    func color(_ opacity: Double = 1) -> Color { Color(.sRGB, red: r, green: g, blue: b, opacity: opacity) }
}

/// Dual-tone neon palette + motion profile for one mood (orb1.png / orb2.png).
struct OrbStyle: Equatable {
    var a: OrbRGB
    var b: OrbRGB
    /// Rotation around the vertical axis, rad/s.
    var spin: Double
    /// Helical twist (rad between poles).
    var twist: Double
    /// Contour deformation amplitude (fraction of radius).
    var ripple: Double
    /// Speed of the ripple phases.
    var flow: Double
    /// Extra amplitude per unit of audio level.
    var audioGain: Double
    var brightness: Double
    /// Strength (0…1) of the slow beacon ring that breathes outside the sphere (needs-you / error cues).
    var beacon: Double = 0

    static func of(_ mood: OrbMood) -> OrbStyle {
        switch mood {
        case .idle: // gentle breathing, cool blue ↔ soft magenta
            return OrbStyle(a: OrbRGB(r: 0.26, g: 0.46, b: 1.00), b: OrbRGB(r: 0.88, g: 0.42, b: 0.92),
                            spin: 0.28, twist: 0.25, ripple: 0.055, flow: 0.45, audioGain: 0.0, brightness: 0.82)
        case .listening: // mic-driven undulation, cyan ↔ magenta
            return OrbStyle(a: OrbRGB(r: 0.12, g: 0.93, b: 0.98), b: OrbRGB(r: 1.00, g: 0.24, b: 0.82),
                            spin: 0.55, twist: 0.35, ripple: 0.065, flow: 0.9, audioGain: 0.17, brightness: 1.0)
        case .thinking: // faster helical twist, electric blue ↔ neon coral
            return OrbStyle(a: OrbRGB(r: 0.20, g: 0.40, b: 1.00), b: OrbRGB(r: 1.00, g: 0.30, b: 0.40),
                            spin: 1.55, twist: 1.35, ripple: 0.10, flow: 2.1, audioGain: 0.05, brightness: 1.0)
        case .acting: // energetic flowing deformation, emerald ↔ amber
            return OrbStyle(a: OrbRGB(r: 0.08, g: 0.93, b: 0.58), b: OrbRGB(r: 1.00, g: 0.72, b: 0.14),
                            spin: 1.1, twist: 0.7, ripple: 0.14, flow: 2.6, audioGain: 0.05, brightness: 1.05)
        case .speaking: // voice harmonics, warm yellow ↔ lavender
            return OrbStyle(a: OrbRGB(r: 1.00, g: 0.86, b: 0.34), b: OrbRGB(r: 0.68, g: 0.48, b: 1.00),
                            spin: 0.7, twist: 0.45, ripple: 0.06, flow: 1.4, audioGain: 0.2, brightness: 1.05)
        case .paused:
            return OrbStyle(a: OrbRGB(r: 0.42, g: 0.50, b: 0.72), b: OrbRGB(r: 0.60, g: 0.48, b: 0.74),
                            spin: 0.12, twist: 0.15, ripple: 0.04, flow: 0.25, audioGain: 0.0, brightness: 0.55)
        case .alert:
            return OrbStyle(a: OrbRGB(r: 1.00, g: 0.30, b: 0.32), b: OrbRGB(r: 1.00, g: 0.64, b: 0.18),
                            spin: 0.9, twist: 0.5, ripple: 0.09, flow: 1.6, audioGain: 0.1, brightness: 1.05)
        case .needsYou: // waiting for the user's answer: warm amber, slow, with a gentle breathing beacon
            return OrbStyle(a: OrbRGB(r: 1.00, g: 0.70, b: 0.20), b: OrbRGB(r: 1.00, g: 0.52, b: 0.30),
                            spin: 0.35, twist: 0.3, ripple: 0.06, flow: 0.7, audioGain: 0.12, brightness: 1.0, beacon: 1)
        case .stopped: // stopped short: muted cool slate, almost still
            return OrbStyle(a: OrbRGB(r: 0.40, g: 0.56, b: 0.74), b: OrbRGB(r: 0.52, g: 0.60, b: 0.70),
                            spin: 0.16, twist: 0.15, ripple: 0.045, flow: 0.3, audioGain: 0.1, brightness: 0.7)
        case .error: // failed: red, steady ring (the flash comes from the pulse fired when the error arrives)
            return OrbStyle(a: OrbRGB(r: 1.00, g: 0.24, b: 0.28), b: OrbRGB(r: 0.92, g: 0.36, b: 0.42),
                            spin: 0.3, twist: 0.2, ripple: 0.05, flow: 0.5, audioGain: 0.1, brightness: 0.95, beacon: 0.55)
        }
    }

    /// Smooth crossfade between moods (colors and motion together).
    func approach(_ target: OrbStyle, _ t: Double) -> OrbStyle {
        func l(_ x: Double, _ y: Double) -> Double { x + (y - x) * t }
        return OrbStyle(a: a.mix(target.a, t), b: b.mix(target.b, t), spin: l(spin, target.spin), twist: l(twist, target.twist),
                        ripple: l(ripple, target.ripple), flow: l(flow, target.flow), audioGain: l(audioGain, target.audioGain),
                        brightness: l(brightness, target.brightness), beacon: l(beacon, target.beacon))
    }
}

/// Animation state carried across frames. Phases are integrated (not `t * speed`) so mood changes never jump.
final class OrbAnimator {
    private(set) var style = OrbStyle.of(.idle)
    private(set) var rotation = 0.0
    private(set) var ripplePhase = 0.0
    private(set) var twistPhase = 0.0
    private(set) var breath = 0.0
    private(set) var level = 0.0
    private(set) var pulse = 0.0 // 1 → 0 after a reactive hit / action
    private(set) var hover = 0.0
    private(set) var ttsMuted = 0.0
    /// 0…1 visibility of the background-job ring, its sweep angle, eased progress, and the job count.
    private(set) var jobRing = 0.0
    private(set) var jobSweep = 0.0
    private(set) var jobProgress: Double?
    private(set) var jobCount = 0
    /// 1 → 0 red flash on takeover; `lockout` eases 0…1 while the lockout runs.
    private(set) var takeoverFlash = 0.0
    private(set) var lockout = 0.0
    private var wasLockedOut = false
    private var lastTime: TimeInterval?
    private var lastPulseCount: Int?

    func step(now: TimeInterval, input: OrbFrameInput) {
        let dt = min(0.1, max(0, now - (lastTime ?? now)))
        lastTime = now
        style = style.approach(.of(input.mood), 1 - exp(-dt * 5))
        // Fast attack, slower release, like a VU meter.
        let target = Double(min(max(input.level, 0), 1))
        level += (target - level) * (1 - exp(-dt * (target > level ? 22 : 7)))
        rotation += dt * style.spin * (1 + level * 0.6)
        ripplePhase += dt * style.flow * (1 + level * 1.5)
        twistPhase += dt * (0.6 + style.twist * 0.8)
        breath += dt * 1.15
        if let lastPulseCount, input.pulse != lastPulseCount { pulse = 1 }
        lastPulseCount = input.pulse
        pulse = max(0, pulse - dt * 2.6)
        hover += ((input.hovering ? 1 : 0) - hover) * (1 - exp(-dt * 10))
        ttsMuted += ((input.ttsMuted ? 1 : 0) - ttsMuted) * (1 - exp(-dt * 6))
        jobRing += ((input.activeJobs > 0 ? 1 : 0) - jobRing) * (1 - exp(-dt * 4))
        jobSweep += dt * 1.6
        if input.activeJobs > 0 { jobCount = input.activeJobs }
        if let target = input.jobProgress {
            jobProgress = (jobProgress ?? target) + (target - (jobProgress ?? target)) * (1 - exp(-dt * 5))
        } else if input.activeJobs > 0 {
            jobProgress = nil
        }
        if input.lockout, !wasLockedOut { takeoverFlash = 1 }
        wasLockedOut = input.lockout
        takeoverFlash = max(0, takeoverFlash - dt * 1.4)
        lockout += ((input.lockout ? 1 : 0) - lockout) * (1 - exp(-dt * 5))
    }
}

struct OrbView: View {
    let input: () -> OrbFrameInput
    /// Pauses the timeline entirely when the orb panel is hidden.
    var running = true
    @State private var animator = OrbAnimator()

    var body: some View {
        // Idle / paused moods are slow: 30 fps is visually identical there and halves the cost.
        let calm = [.idle, .paused, .stopped].contains(input().mood)
        TimelineView(.animation(minimumInterval: calm ? 1.0 / 30 : 1.0 / 60, paused: !running)) { timeline in
            Canvas(rendersAsynchronously: true) { context, size in
                let frame = input()
                animator.step(now: timeline.date.timeIntervalSinceReferenceDate, input: frame)
                OrbRenderer.draw(in: &context, size: size, animator: animator)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("OpenDive")
        .accessibilityValue(input().mood.rawValue)
        .accessibilityAddTraits(.isButton)
    }
}

enum OrbRenderer {
    static let ribbons = 12
    static let segments = 72

    static func draw(in context: inout GraphicsContext, size: CGSize, animator a: OrbAnimator) {
        let c = CGPoint(x: size.width / 2, y: size.height / 2)
        let radius = OrbGeometry.orbRadius
        let s = a.style
        let mid = s.a.mix(s.b, 0.5)

        // Outer aura (soft, tinted by the palette; swells with voice and on pulses).
        let aura = radius * (1.12 + 0.05 * sin(a.breath) + 0.10 * a.level + 0.12 * a.pulse)
        context.drawLayer { layer in
            layer.addFilter(.blur(radius: 9))
            layer.fill(Path(ellipseIn: CGRect(x: c.x - aura, y: c.y - aura, width: aura * 2, height: aura * 2)),
                       with: .radialGradient(Gradient(colors: [mid.color(0.0), s.a.color(0.20 * s.brightness), s.b.color(0.0)]),
                                             center: c, startRadius: radius * 0.6, endRadius: aura))
        }

        // Translucent dark glass sphere.
        let disc = CGRect(x: c.x - radius, y: c.y - radius, width: radius * 2, height: radius * 2)
        context.fill(Path(ellipseIn: disc), with: .radialGradient(
            Gradient(colors: [Color(.sRGB, red: 0.07, green: 0.08, blue: 0.13, opacity: 0.80),
                              Color(.sRGB, red: 0.02, green: 0.02, blue: 0.05, opacity: 0.92)]),
            center: CGPoint(x: c.x - radius * 0.25, y: c.y - radius * 0.3), startRadius: 0, endRadius: radius * 1.1))

        // Ribbons: back halves dim, front halves bright with bloom.
        var back = Path()
        var front = Path()
        let ribbonRadius = radius * 0.72 * (1 + 0.025 * sin(a.breath) + 0.06 * a.level)
        let tilt = 0.38 + 0.08 * sin(a.breath * 0.37)
        let (sinTilt, cosTilt) = (sin(tilt), cos(tilt))
        let focal = radius * 3.4
        let amp = s.ripple + s.audioGain * a.level
        for i in 0..<ribbons {
            let u = Double(i) / Double(ribbons - 1) // 0 … 1, pole to pole
            let phi = (u - 0.5) * .pi * 0.86
            let (sinPhi, cosPhi) = (sin(phi), cos(phi))
            let helix = s.twist * sin(a.twistPhase + u * 2.4) * (u - 0.5) * 2
            var previous: (CGPoint, Bool)?
            for j in 0...segments {
                let theta = Double(j) / Double(segments) * 2 * .pi
                // Contour deformation: low lobes + finer travelling harmonics (voice adds the highest one).
                let d = 1
                    + amp * sin(3 * theta + 2.1 * phi + a.ripplePhase) * cos(2 * phi - a.ripplePhase * 0.7)
                    + amp * 0.55 * sin(5 * theta - 3 * phi - a.ripplePhase * 1.3 + Double(i) * 0.4)
                    + s.audioGain * a.level * 0.35 * sin(7 * theta + a.ripplePhase * 2.2 + Double(i))
                let lift = amp * 0.9 * sin(4 * theta + a.ripplePhase * 1.1 + Double(i) * 0.7) * cosPhi
                let angle = theta + a.rotation + helix
                var x = ribbonRadius * d * cosPhi * cos(angle)
                var y = ribbonRadius * (sinPhi + lift)
                var z = ribbonRadius * d * cosPhi * sin(angle)
                // Tilt toward the viewer so the latitude loops read as 3D ellipses.
                (y, z) = (y * cosTilt - z * sinTilt, y * sinTilt + z * cosTilt)
                let scale = focal / (focal - z)
                x *= scale
                y *= scale
                let point = CGPoint(x: c.x + x, y: c.y - y)
                let isFront = z >= 0
                if let (prevPoint, prevFront) = previous {
                    // A segment touching the front half is drawn bright (no gaps at the silhouette).
                    if isFront || prevFront {
                        front.move(to: prevPoint)
                        front.addLine(to: point)
                    } else {
                        back.move(to: prevPoint)
                        back.addLine(to: point)
                    }
                }
                previous = (point, isFront)
            }
        }

        // Dual-tone sweep (orb1.png: one hue on the left, the other on the right), slowly orbiting with the rotation.
        let sweep = a.rotation * 0.35
        let (dx, dy) = (cos(sweep) * ribbonRadius, sin(sweep) * ribbonRadius * 0.6)
        let gradient = GraphicsContext.Shading.linearGradient(
            Gradient(stops: [.init(color: s.a.color(), location: 0.18), .init(color: s.b.color(), location: 0.82)]),
            startPoint: CGPoint(x: c.x - dx, y: c.y - dy), endPoint: CGPoint(x: c.x + dx, y: c.y + dy))
        let glow = s.brightness * (0.85 + 0.35 * a.pulse + 0.25 * a.hover)
        let stroke = StrokeStyle(lineWidth: 1.05, lineCap: .round, lineJoin: .round)

        context.drawLayer { layer in
            layer.clip(to: Path(ellipseIn: disc.insetBy(dx: -2, dy: -2)))
            layer.opacity = 0.32 * s.brightness
            layer.stroke(back, with: gradient, style: StrokeStyle(lineWidth: 0.8, lineCap: .round))
        }
        context.drawLayer { layer in
            layer.blendMode = .plusLighter
            layer.addFilter(.blur(radius: 2.6))
            layer.opacity = min(1, 0.75 * glow)
            layer.stroke(front, with: gradient, style: StrokeStyle(lineWidth: 3.2, lineCap: .round, lineJoin: .round))
        }
        context.drawLayer { layer in
            layer.blendMode = .plusLighter
            layer.opacity = min(1, glow)
            layer.stroke(front, with: gradient, style: stroke)
        }

        // Glass rim + specular highlight.
        context.stroke(Path(ellipseIn: disc.insetBy(dx: 0.5, dy: 0.5)),
                       with: .color(.white.opacity(0.10 + 0.12 * a.hover)), lineWidth: 1)
        context.drawLayer { layer in
            layer.addFilter(.blur(radius: 4))
            layer.fill(Path(ellipseIn: CGRect(x: c.x - radius * 0.55, y: c.y - radius * 0.86, width: radius * 0.8, height: radius * 0.32)),
                       with: .color(.white.opacity(0.07)))
        }

        // Reactive-hit / action pulse: a crisp ring expanding out of the sphere.
        if a.pulse > 0.01 {
            let r = radius * (1.0 + 0.32 * (1 - a.pulse))
            context.stroke(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                           with: .color(s.b.mix(.init(r: 1, g: 1, b: 1), 0.3).color(0.55 * a.pulse)), lineWidth: 1.4)
        }

        // Beacon: a soft ring breathing just outside the sphere (~0.5 Hz) — "needs you" (amber) / "failed" (red).
        if s.beacon > 0.01 {
            let wave = 0.5 + 0.5 * sin(a.breath * 2.7)
            let r = radius * (1.06 + 0.07 * wave)
            context.drawLayer { layer in
                layer.addFilter(.blur(radius: 1.5))
                layer.stroke(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                             with: .color(s.a.color(s.beacon * (0.25 + 0.45 * wave))), lineWidth: 2)
            }
        }

        // Background Hermes jobs: an emerald → gold ring just outside the sphere. Determinate progress fills the arc;
        // indeterminate work sweeps a quarter arc around it. A count dot appears for 2+ jobs.
        if a.jobRing > 0.01 {
            let r = radius * 1.13
            let ringRect = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
            let emerald = OrbRGB(r: 0.06, g: 0.84, b: 0.55), gold = OrbRGB(r: 1.0, g: 0.76, b: 0.22)
            context.stroke(Path(ellipseIn: ringRect), with: .color(emerald.color(0.14 * a.jobRing)), lineWidth: 2)
            let start: Angle, end: Angle
            if let progress = a.jobProgress {
                start = .degrees(-90)
                end = .degrees(-90 + 360 * max(0.04, min(1, progress)))
            } else {
                let head = a.jobSweep.truncatingRemainder(dividingBy: 2 * .pi)
                start = .radians(head)
                end = .radians(head + .pi / 2)
            }
            var arc = Path()
            arc.addArc(center: c, radius: r, startAngle: start, endAngle: end, clockwise: false)
            let shading = GraphicsContext.Shading.linearGradient(
                Gradient(colors: [emerald.color(0.95 * a.jobRing), gold.color(0.95 * a.jobRing)]),
                startPoint: CGPoint(x: c.x - r, y: c.y + r), endPoint: CGPoint(x: c.x + r, y: c.y - r))
            context.drawLayer { layer in
                layer.blendMode = .plusLighter
                layer.addFilter(.blur(radius: 2))
                layer.stroke(arc, with: shading, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
            }
            context.stroke(arc, with: shading, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
            if a.jobCount > 1 {
                let dot = CGPoint(x: c.x + radius * 0.78, y: c.y - radius * 0.78)
                context.fill(Path(ellipseIn: CGRect(x: dot.x - 6.5, y: dot.y - 6.5, width: 13, height: 13)),
                             with: .color(emerald.mix(gold, 0.35).color(0.85 * a.jobRing)))
                context.draw(Text("\(a.jobCount)").font(.system(size: 8, weight: .bold)).foregroundColor(.black.opacity(0.8)), at: dot)
            }
        }

        // Takeover: a crisp red ring flashes out once, then a faint red rim holds for the lockout.
        if a.takeoverFlash > 0.01 || a.lockout > 0.01 {
            let red = OrbRGB(r: 1.0, g: 0.27, b: 0.30)
            if a.takeoverFlash > 0.01 {
                let r = radius * (1.02 + 0.4 * (1 - a.takeoverFlash))
                context.stroke(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                               with: .color(red.color(0.85 * a.takeoverFlash)), lineWidth: 2.4)
            }
            context.stroke(Path(ellipseIn: disc.insetBy(dx: 0.5, dy: 0.5)), with: .color(red.color(0.45 * a.lockout)), lineWidth: 1.4)
        }

        // Voice responses off: a small speaker-slash badge on the lower-right rim.
        if a.ttsMuted > 0.01 {
            let badge = CGPoint(x: c.x + radius * 0.74, y: c.y + radius * 0.74)
            context.fill(Path(ellipseIn: CGRect(x: badge.x - 8, y: badge.y - 8, width: 16, height: 16)),
                         with: .color(Color(.sRGB, red: 0.05, green: 0.06, blue: 0.09, opacity: 0.9 * a.ttsMuted)))
            context.draw(Text(Image(systemName: "speaker.slash.fill")).font(.system(size: 8.5))
                            .foregroundColor(.white.opacity(0.75 * a.ttsMuted)), at: badge)
        }
    }
}
