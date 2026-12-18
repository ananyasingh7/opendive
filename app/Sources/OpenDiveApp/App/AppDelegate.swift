// ABOUTME: App lifecycle: Dock icon + main menu, menu bar item, global hotkey, onboarding/settings windows, daemon startup,
// ABOUTME: and clean shutdown (session stop → daemon stdin EOF → terminate) on quit.

import AppKit
import Carbon.HIToolbox
import OpenDiveCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let settings = SettingsStore()
    private lazy var model = AppModel(settings: settings)
    private let permissions = PermissionCenter()
    private var menuBar: MenuBarController?
    private var orb: OrbPanelController?
    private var hotkey: GlobalHotkey?
    private var onboardingWindow: NSWindow?
    private var settingsWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let info = Bundle.main.infoDictionary ?? [:]
        Flight.rec("app", "launch", [
            "version": .of(info["CFBundleShortVersionString"] as? String), "build": .of(info["CFBundleVersion"] as? String),
            "bundle_path": .string(Bundle.main.bundlePath), "pid": .of(ProcessInfo.processInfo.processIdentifier),
            "os": .string(ProcessInfo.processInfo.operatingSystemVersionString),
            "log_root": .string(FlightRecorder.app.rootDirectory.path),
        ])
        NSApp.setActivationPolicy(.regular)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSApp.applicationIconImage = AppIcon.make()
        NSApp.mainMenu = buildMainMenu()

        model.launch()
        orb = OrbPanelController(model: model, settings: settings, openSettings: { [weak self] in self?.showSettings() })
        menuBar = MenuBarController(model: model,
                                    openSettings: { [weak self] in self?.showSettings() },
                                    openOnboarding: { [weak self] in self?.showOnboarding() })
        hotkey = GlobalHotkey { [weak self] in self?.model.toggleSession(trigger: .hotkey) }
        model.registerHotkey = { [weak self] spec in self?.hotkey?.register(spec) ?? OSStatus(eventNotHandledErr) }
        model.applyHotkey(settings.hotkey) // registers, logs the status, and checks other apps' shortcuts

        permissions.refresh()
        if !settings.onboardingCompleted || !permissions.allSystemPermissionsGranted || KeychainStore.loadAPIKey() == nil {
            showOnboarding()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Dock click: finish setup if needed, otherwise toggle the session (mockup flow 02).
        permissions.refresh()
        let sender = Self.reopenSender()
        let decision = ReopenPolicy.decide(senderPid: sender.pid, ownPid: ProcessInfo.processInfo.processIdentifier,
                                           senderBundleId: sender.bundleId)
        Flight.rec("app", "reopen", ["sender_pid": .of(sender.pid), "sender_bundle": .of(sender.bundleId),
                                     "has_visible_windows": .bool(flag), "decision": .string(String(describing: decision))])
        guard case .toggle(let trigger) = decision else { return false } // our own focus_app must never stop a session
        if !settings.onboardingCompleted || !permissions.allSystemPermissionsGranted {
            showOnboarding()
        } else {
            model.toggleSession(trigger: trigger)
        }
        return false
    }

    /// Who sent the current reopen Apple event ('rapp'): Dock, another app, or OpenDive itself.
    private static func reopenSender() -> (pid: Int32?, bundleId: String?) {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              let pidDescriptor = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr)) else { return (nil, nil) }
        let pid = pidDescriptor.int32Value
        guard pid > 0 else { return (nil, nil) }
        return (pid, NSRunningApplication(processIdentifier: pid)?.bundleIdentifier)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        Flight.rec("app", "quit", ["dropped_events": .of(FlightRecorder.app.droppedCount)])
        hotkey?.unregister()
        model.shutdown()
        FlightRecorder.app.flush()
    }

    // MARK: Windows

    @objc func showOnboarding() {
        if onboardingWindow == nil {
            let view = OnboardingView(permissions: permissions, model: model) { [weak self] in
                guard let self else { return }
                self.settings.onboardingCompleted = true
                self.onboardingWindow?.close()
                self.model.installTapIfPossible()
            }
            onboardingWindow = makeWindow(title: "Set up OpenDive", content: view)
        }
        present(onboardingWindow)
    }

    @objc func showSettings() {
        if settingsWindow == nil {
            let view = SettingsView(model: model, settings: settings,
                                    onHotkeyChange: { [weak self] spec in self?.model.applyHotkey(spec) },
                                    onDone: { [weak self] in self?.settingsWindow?.close() },
                                    onResetOrb: { [weak self] in self?.resetOrbPosition() })
            settingsWindow = makeWindow(title: "OpenDive settings", content: view)
        }
        present(settingsWindow)
    }

    private func makeWindow<V: View>(title: String, content: V) -> NSWindow {
        let controller = NSHostingController(rootView: content)
        let window = NSWindow(contentViewController: controller)
        window.title = title
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.backgroundColor = NSColor(srgbRed: 0x1A / 255, green: 0x1C / 255, blue: 0x20 / 255, alpha: 1)
        window.isReleasedWhenClosed = false
        // Settings/onboarding never show user data, but keep all OpenDive chrome out of captures for consistency.
        window.sharingType = .none
        window.center()
        return window
    }

    private func present(_ window: NSWindow?) {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: Menu

    private func buildMainMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu(title: "OpenDive")
        appMenu.addItem(withTitle: "About OpenDive", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",").target = self
        appMenu.addItem(withTitle: "Permissions & setup…", action: #selector(showOnboarding), keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide OpenDive", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit OpenDive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        // Standard Edit menu so ⌘C/⌘V/⌘A work in text fields.
        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit

        let sessionItem = NSMenuItem()
        main.addItem(sessionItem)
        let session = NSMenu(title: "Session")
        session.addItem(withTitle: "Start / end session", action: #selector(toggleSession), keyEquivalent: "").target = self
        session.addItem(withTitle: "Orb controls", action: #selector(openOrbControls), keyEquivalent: "k").target = self
        session.addItem(withTitle: "Toggle transcript", action: #selector(toggleDrawer), keyEquivalent: "t").target = self
        session.addItem(withTitle: "Stop speaking", action: #selector(stopSpeaking), keyEquivalent: ".").target = self
        sessionItem.submenu = session
        return main
    }

    @objc private func toggleSession() { model.toggleSession(trigger: .menu) }
    @objc private func toggleDrawer() {
        model.drawerOpen.toggle()
        if model.drawerOpen { model.controlsOpen = true }
    }
    @objc private func openOrbControls() { orb?.focusInput() }
    @objc private func stopSpeaking() { model.interruptSpeech(reason: .userHotkey) }
    func resetOrbPosition() { orb?.resetPosition() }
}

/// Runtime Dock icon: the OpenDive mark on a light rounded square (mockup .dock-app.opendive).
enum AppIcon {
    static func make() -> NSImage {
        NSImage(size: NSSize(width: 512, height: 512), flipped: true) { rect in
            let inset = rect.insetBy(dx: 50, dy: 50)
            NSColor(srgbRed: 0xF3 / 255, green: 0xF4 / 255, blue: 0xF6 / 255, alpha: 1).setFill()
            NSBezierPath(roundedRect: inset, xRadius: 92, yRadius: 92).fill()
            let s = inset.width / 24 * 0.62
            let ox = inset.midX - 12 * s, oy = inset.midY - 11 * s
            let path = NSBezierPath()
            path.move(to: NSPoint(x: ox + 12 * s, y: oy + 3 * s))
            path.line(to: NSPoint(x: ox + 20 * s, y: oy + 19 * s))
            path.line(to: NSPoint(x: ox + 12 * s, y: oy + 15 * s))
            path.line(to: NSPoint(x: ox + 4 * s, y: oy + 19 * s))
            path.close()
            path.lineWidth = 1.5 * s
            path.lineJoinStyle = .round
            NSColor(srgbRed: 0x11 / 255, green: 0x12 / 255, blue: 0x15 / 255, alpha: 1).setStroke()
            path.stroke()
            return true
        }
    }
}
