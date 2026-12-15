// ABOUTME: Borderless, transparent, click-through overlay window per display (SPEC §7.3) and its controller.
// ABOUTME: ignoresMouseEvents = true, sharingType = .none, level = screenSaver − 1, joins all Spaces incl. full-screen apps.

import AppKit
import SwiftUI

final class OverlayWindow: NSWindow {
    let displayID: CGDirectDisplayID

    init(screen: NSScreen, displayID: CGDirectDisplayID) {
        self.displayID = displayID
        super.init(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        sharingType = .none
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue - 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isReleasedWhenClosed = false
        animationBehavior = .none
        setFrame(screen.frame, display: false)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class OverlayController {
    private let model: OverlayModel
    private var windows: [CGDirectDisplayID: OverlayWindow] = [:]
    private var screenObserver: NSObjectProtocol?

    init(model: OverlayModel) {
        self.model = model
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.rebuild() }
        }
    }

    /// One overlay per connected display; content renders only on the captured display.
    func rebuild() {
        let screens = NSScreen.screens
        let ids = Set(screens.compactMap(DisplayCatalog.displayID(of:)))
        for (id, window) in windows where !ids.contains(id) {
            window.orderOut(nil)
            windows.removeValue(forKey: id)
        }
        for screen in screens {
            guard let id = DisplayCatalog.displayID(of: screen) else { continue }
            if let existing = windows[id] {
                existing.setFrame(screen.frame, display: true)
                continue
            }
            let window = OverlayWindow(screen: screen, displayID: id)
            window.contentView = NSHostingView(rootView: OverlayRootView(model: model, displayID: id))
            windows[id] = window
        }
        refreshVisibility()
    }

    func refreshVisibility() {
        for window in windows.values {
            if model.sessionState.isActive {
                window.orderFrontRegardless()
            } else {
                window.orderOut(nil)
            }
        }
    }

    func tearDown() {
        windows.values.forEach { $0.orderOut(nil) }
        windows.removeAll()
    }
}
