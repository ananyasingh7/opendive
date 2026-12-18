// ABOUTME: Menu bar status item with live status dot and a SwiftUI popover (mockup .menubar-dropdown).
// ABOUTME: Quick actions: start/end session, switch Act/Guide, settings, permissions & setup, quit.

import AppKit
import Combine
import OpenDiveCore
import SwiftUI

struct MenuPopoverView: View {
    @ObservedObject var model: AppModel
    var openSettings: () -> Void
    var openOnboarding: () -> Void
    var close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(statusText)
                Spacer()
                Text("127.0.0.1").font(Theme.mono)
            }
            .font(.system(size: 11))
            .foregroundStyle(Theme.textMuted)
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .padding(.bottom, 4)
            separator
            MenuRow(title: model.sessionState.isActive ? "End OpenDive" : "Start OpenDive",
                    trailing: AnyView(Keycap(text: model.settings.hotkey.displayString.replacingOccurrences(of: " + ", with: " ")))) {
                close()
                model.toggleSession(trigger: .menu)
            }
            VoiceMenuRows(model: model, settings: model.settings)
            if let jobs = model.jobs.latestStatusSummary {
                MenuRow(title: jobs, trailing: model.jobs.activeCount > 0
                            ? AnyView(Circle().fill(Theme.hermesGold).frame(width: 6, height: 6)) : nil) {
                    close()
                    model.jobsOpen = true
                    model.controlsOpen = true
                }
            }
            MenuRow(title: "Switch Act / Guide mode",
                    trailing: AnyView(Text(model.mode == .act ? "Act" : "Guide").font(.system(size: 11)).foregroundStyle(Theme.textMuted))) {
                model.setMode(model.mode == .act ? .guide : .act)
            }
            separator
            MenuRow(title: "Settings", trailing: AnyView(Keycap(text: "⌘ ,"))) {
                close()
                openSettings()
            }
            MenuRow(title: "Permissions & setup", trailing: nil) {
                close()
                openOnboarding()
            }
            .help(ControlPermissionCopy().settingsPath)
            separator
            MenuRow(title: "Quit OpenDive", trailing: AnyView(Keycap(text: "⌘ Q"))) {
                NSApp.terminate(nil)
            }
        }
        .padding(6)
        .frame(width: 248)
        .background(Color(hex: 0x1A1C20, alpha: 0.96))
        .preferredColorScheme(.dark)
    }

    private var statusText: String {
        guard model.sessionState.isActive else {
            return model.connection == .connected ? "Idle · Ready" : "Idle · \(model.daemonStatus)"
        }
        return "\(model.sessionState.label) · \(model.mode == .act ? "Act" : "Guide")"
    }

    private var separator: some View {
        Rectangle().fill(Theme.hairline).frame(height: 1).padding(.horizontal, 6).padding(.vertical, 4)
    }
}

/// Voice responses toggle (+ "Stop speaking" while OpenDive talks). Observes settings directly so it refreshes.
private struct VoiceMenuRows: View {
    @ObservedObject var model: AppModel
    @ObservedObject var settings: SettingsStore

    var body: some View {
        MenuRow(title: "Voice responses",
                trailing: AnyView(Text(settings.ttsEnabled ? "On" : "Off").font(.system(size: 11))
                    .foregroundStyle(settings.ttsEnabled ? Theme.textSecondary : Theme.dangerText))) {
            model.setTTSEnabled(!settings.ttsEnabled)
        }
        if model.assistantSpeaking {
            MenuRow(title: "Stop speaking", trailing: AnyView(Keycap(text: "Esc"))) {
                model.interruptSpeech(reason: .userClick)
            }
        }
    }
}

private struct MenuRow: View {
    let title: String
    let trailing: AnyView?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title).font(.system(size: 12.5)).foregroundStyle(Theme.textPrimary)
                Spacer()
                trailing
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 7).fill(hovering ? Color.white.opacity(0.08) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

@MainActor
final class MenuBarController: NSObject {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private let model: AppModel
    private var cancellables = Set<AnyCancellable>()

    init(model: AppModel, openSettings: @escaping () -> Void, openOnboarding: @escaping () -> Void) {
        self.model = model
        super.init()
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = NSHostingController(rootView: MenuPopoverView(
            model: model, openSettings: openSettings, openOnboarding: openOnboarding,
            close: { [weak self] in self?.popover.performClose(nil) }))

        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover)
            button.imagePosition = .imageLeading
            button.title = " OpenDive"
            button.font = NSFont.systemFont(ofSize: 12)
            button.setAccessibilityLabel("OpenDive")
        }
        model.$sessionState
            .combineLatest(model.$mode)
            .sink { [weak self] state, mode in self?.updateIcon(state: state, mode: mode) }
            .store(in: &cancellables)
    }

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    /// 7 pt status dot (mockup .status-dot) tinted by state.
    private func updateIcon(state: SessionState, mode: SessionMode) {
        let color: NSColor = {
            switch state.accent {
            case .muted: return NSColor(srgbRed: 0x6E / 255, green: 0x74 / 255, blue: 0x82 / 255, alpha: 1)
            case .listen: return mode == .guide ? NSColor(srgbRed: 0.85, green: 0.47, blue: 0.02, alpha: 1) : NSColor(srgbRed: 0.02, green: 0.71, blue: 0.83, alpha: 1)
            case .act: return NSColor(srgbRed: 0.23, green: 0.51, blue: 0.96, alpha: 1)
            case .guide, .paused: return NSColor(srgbRed: 0.85, green: 0.47, blue: 0.02, alpha: 1)
            case .confirm: return NSColor(srgbRed: 0.94, green: 0.27, blue: 0.27, alpha: 1)
            }
        }()
        let image = NSImage(size: NSSize(width: 7, height: 7), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect).fill()
            return true
        }
        image.isTemplate = false
        statusItem.button?.image = image
    }
}
