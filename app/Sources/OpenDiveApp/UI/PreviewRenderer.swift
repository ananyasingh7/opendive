// ABOUTME: Debug-only `--render-previews <dir>` mode: renders key SwiftUI surfaces offscreen to PNG with sample data,
// ABOUTME: so visual parity with mockups/index.html can be checked without permissions, a daemon, or a live session.

#if DEBUG
import AppKit
import OpenDiveCore
import SwiftUI

@MainActor
enum PreviewRenderer {
    static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard let flag = args.firstIndex(of: "--render-previews"), flag + 1 < args.count else { return false }
        let dir = URL(fileURLWithPath: args[flag + 1], isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSApp.appearance = NSAppearance(named: .darkAqua)

        let settings = SettingsStore(defaults: UserDefaults(suiteName: "com.opendive.previews")!)
        let model = AppModel(settings: settings)
        model.seedPreviewContent()
        let permissions = PermissionCenter()

        render(orbGallery(), name: "orb-moods", to: dir)
        render(OrbControlsView(model: model, settings: settings, openSettings: {}).padding(24).background(Theme.stage),
               name: "orb-controls", to: dir)
        render(VStack(alignment: .center, spacing: 10) {
            VoiceCaptionChip(caption: .listening, level: 0.7)
            VoiceCaptionChip(caption: .transcribing(""), level: 0)
            VoiceCaptionChip(caption: .transcribing("open the project folder and"), level: 0)
            VoiceCaptionChip(caption: .heard("Open the project folder and rename the draft"), level: 0)
            VoiceCaptionChip(caption: .working(status: "Thinking…", heard: "create an event on the 16th"), level: 0)
            VoiceCaptionChip(caption: .working(status: "Double-clicking…", heard: "create an event on the 16th"), level: 0)
            VoiceCaptionChip(caption: .working(status: "Speaking…", heard: nil), level: 0)
            VoiceCaptionChip(caption: .muted, level: 0)
            VoiceCaptionChip(caption: .noInput, level: 0)
            VoiceCaptionChip(caption: .modelsNotReady("Voice models downloading · 42%"), level: 0)
            VoiceCaptionChip(caption: .needsYou("Before I build the US map: do you want a stylized drawn outline, or labeled regions/sticky notes for states?"),
                             level: 0, onDismiss: {})
            VoiceCaptionChip(caption: .stopped(reason: .actionLimit,
                                               text: "Stopped at the 18-action limit in Freeform. I clicked 8 times and dragged 8 times but couldn't verify the result.",
                                               hint: TurnEndReason.actionLimit.hint), level: 0, onDismiss: {})
            VoiceCaptionChip(caption: .stopped(reason: .unexpectedError, text: TurnEndReason.unexpectedError.fallbackText, hint: nil),
                             level: 0, onDismiss: {})
            VoiceCaptionChip(caption: .stopped(reason: .bargeIn, text: TurnEndReason.bargeIn.fallbackText, hint: nil), level: 0, onDismiss: {})
        }.padding(24).background(Theme.stage), name: "voice-captions", to: dir)
        render(OnboardingView(permissions: permissions, model: model, onFinish: {}), name: "onboarding", to: dir)
        render(SettingsView(model: model, settings: settings, onHotkeyChange: { _ in }, onDone: {}), name: "settings", to: dir)
        render(MenuPopoverView(model: model, openSettings: {}, openOnboarding: {}, close: {}), name: "menu", to: dir)
        render(TakeoverChipView(onResume: {}, onEnd: {}).background(Theme.stage), name: "takeover-chip", to: dir)
        render(overlaySample(), name: "overlay", to: dir)
        renderHermes(to: dir)
        print("rendered previews to \(dir.path)")
        return true
    }

    /// Every mood at 3× (orb1.png / orb2.png parity check), two time offsets each so motion variety is visible.
    private static func orbGallery() -> some View {
        let moods = OrbMood.allCases
        return VStack(spacing: 18) {
            ForEach([0.0, 2.7], id: \.self) { offset in
                HStack(spacing: 18) {
                    ForEach(moods, id: \.self) { mood in
                        VStack(spacing: 6) {
                            Canvas { context, size in
                                let animator = OrbAnimator()
                                let level: Float = mood == .listening || mood == .speaking ? (offset > 0 ? 0.9 : 0.4) : 0
                                // Converge style/level, then render a representative frame.
                                for k in 0...(90 + Int(offset * 30)) {
                                    animator.step(now: Double(k) / 30,
                                                  input: OrbFrameInput(mood: mood, level: level, pulse: 0, hovering: false,
                                                                       ttsMuted: mood == .needsYou))
                                }
                                context.scaleBy(x: 3, y: 3)
                                OrbRenderer.draw(in: &context, size: CGSize(width: size.width / 3, height: size.height / 3), animator: animator)
                            }
                            .frame(width: OrbGeometry.panelSide * 3, height: OrbGeometry.panelSide * 3)
                            Text(mood.rawValue).font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                        }
                    }
                }
            }
        }
        .padding(24)
        .background(Color.black)
    }

    /// v1.4: orb with the job ring + lockout, accent row, controls with the jobs drawer, Hermes settings pane, captions.
    private static func renderHermes(to dir: URL) {
        let settings = SettingsStore(defaults: UserDefaults(suiteName: "com.opendive.previews.hermes")!)
        let model = AppModel(settings: settings)
        model.seedPreviewContent()
        model.seedHermesPreview()
        let inputs: [(String, OrbFrameInput)] = [
            ("1 job · 45%", OrbFrameInput(mood: .listening, level: 0.3, pulse: 0, hovering: false, activeJobs: 1, jobProgress: 0.45)),
            ("2 jobs · sweep", OrbFrameInput(mood: .acting, level: 0, pulse: 0, hovering: false, activeJobs: 2, jobProgress: nil)),
            ("taken over", OrbFrameInput(mood: .paused, level: 0, pulse: 0, hovering: false, lockout: true)),
        ]
        render(HStack(spacing: 18) {
            ForEach(inputs.indices, id: \.self) { i in
                VStack(spacing: 6) {
                    Canvas { context, size in
                        let animator = OrbAnimator()
                        for k in 0...(i == 2 ? 12 : 90) { animator.step(now: Double(k) / 30, input: inputs[i].1) }
                        context.scaleBy(x: 3, y: 3)
                        OrbRenderer.draw(in: &context, size: CGSize(width: size.width / 3, height: size.height / 3), animator: animator)
                    }
                    .frame(width: OrbGeometry.panelSide * 3, height: OrbGeometry.panelSide * 3)
                    Text(inputs[i].0).font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                }
            }
        }.padding(24).background(Color.black), name: "hermes-orb", to: dir)
        render(VStack(spacing: 10) {
            OrbAccentRow(accents: model.orbAccents)
            OrbAccentRow(accents: OrbAccents(sourceBadge: "Hermes Task", chips: [.init(text: OrbAccents.hermesOfflineText, tone: .amber)]))
            OrbAccentRow(accents: OrbAccents(chips: [.init(text: OrbAccents.takenOverText, tone: .red)]))
            VoiceCaptionChip(caption: .micPaused(MicPauseReason.listeningWindow.caption), level: 0)
            VoiceCaptionChip(caption: .micPaused(MicPauseReason.otherMicActive.caption), level: 0)
        }.padding(24).background(Theme.stage), name: "hermes-accents", to: dir)
        render(OrbControlsView(model: model, settings: settings, openSettings: {}).padding(24).background(Theme.stage),
               name: "hermes-jobs-drawer", to: dir)
        render(SettingsView(model: model, settings: settings, onHotkeyChange: { _ in }, onDone: {}, initialPane: .hermes),
               name: "hermes-settings", to: dir)
    }

    private static func overlaySample() -> some View {
        let overlay = OverlayModel()
        overlay.setDisplay(DisplayInfo(id: 1, name: "Preview", quartzBounds: CGRect(x: 0, y: 0, width: 1200, height: 700),
                                       cocoaFrame: CGRect(x: 0, y: 0, width: 1200, height: 700), scale: 2))
        overlay.sessionState = .guiding
        overlay.mode = .guide
        let commands: [String] = [
            #"{"op":"add","annotation":{"id":"h1","kind":"highlight","data":{"shape":"box","bounds":[620,180,760,230],"color":"amber","label":"Step 1 · Layer"}}}"#,
            #"{"op":"add","annotation":{"id":"h2","kind":"highlight","data":{"shape":"circle","bounds":[820,170,880,270],"color":"blue","label":"Here"}}}"#,
            #"{"op":"add","annotation":{"id":"s1","kind":"highlight","data":{"shape":"spotlight","bounds":[80,80,300,200],"label":"Click Export when ready"}}}"#,
            #"{"op":"add","annotation":{"id":"a1","kind":"arrow","data":{"from":[400,420],"to":[620,240],"color":"amber","label":"Click here"}}}"#,
            #"{"op":"add","annotation":{"id":"c1","kind":"callout","data":{"pos":[360,300],"text":"Change Blend mode from Normal to Soft Light so the horizon blends naturally.","style":"step"}}}"#,
            #"{"op":"add","annotation":{"id":"d1","kind":"diagram","data":{"pos":[100,700],"title":"Export flow","nodes":[{"id":"n1","label":"Select Horizon mask"},{"id":"n2","label":"Blend: Soft Light","highlight":true},{"id":"n3","label":"Export WebP"}],"edges":[{"from":"n1","to":"n2"},{"from":"n2","to":"n3"}]}}}"#,
            #"{"op":"add","annotation":{"id":"f1","kind":"draw","data":{"strokes":[{"points":[[620,560],[680,550],[740,565],[800,552]],"color":"amber","width":2.5}]}}}"#,
        ]
        for json in commands {
            if let command = try? JSONDecoder().decode(OverlayCommandPayload.self, from: Data(json.utf8)) { overlay.apply(command) }
        }
        overlay.mode = .act
        overlay.cursorMoved(to: CGPoint(x: 980, y: 480))
        overlay.mode = .guide
        return OverlayRootView(model: overlay, displayID: 1)
            .frame(width: 1200, height: 700)
            .background(LinearGradient(colors: [Color(hex: 0x12151C), Color(hex: 0x171B24)], startPoint: .topLeading, endPoint: .bottomTrailing))
    }

    private static func render<V: View>(_ view: V, name: String, to dir: URL) {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, .dark))
        let size = host.fittingSize
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = NSColor(srgbRed: 0x0C / 255, green: 0x0D / 255, blue: 0x0F / 255, alpha: 1)
        window.contentView = host
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3)) // let animations / async layout settle
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("\(name).png"))
    }
}

extension AppModel {
    /// Sample transcript + telemetry used only by the preview renderer.
    func seedPreviewContent() {
        applyPreviewState(
            state: .listening,
            transcript: [
                TranscriptEntry(id: "1", role: .assistant, text: "OpenDive is listening locally. Speak a command or type below.",
                                toolSummary: "deepseek/deepseek-v4.1-flash-1214 · Normal", time: Date()),
                TranscriptEntry(id: "2", role: .user, text: "Grab the Q4 release date from Finder and add it to the Mail draft", toolSummary: nil, time: Date()),
                TranscriptEntry(id: "3", role: .assistant, text: "Checking Q4-Launch-Plan.md in Finder and inserting Dec 18, 2026 into your Mail draft.",
                                toolSummary: "mouse_click(element_id=\"e1\")", time: Date()),
            ],
            telemetry: TelemetryPayload(promptTokens: 1420, completionTokens: 184, cachedTokens: 1150, sessionCostUsd: 0.0004, ttftMs: 340))
    }
}
#endif
