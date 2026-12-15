// ABOUTME: Hosts the pill + drawer in a non-activating floating NSPanel locked at bottom-center; only the grip handle moves it.
// ABOUTME: Shown while a session is active; resizes around a fixed bottom-center anchor when the drawer or caption toggles.

import AppKit
import Combine
import SwiftUI

final class PillPanel: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .statusBar
        sharingType = .none
        // Clicking/typing in the pill must never slide it: only the dedicated grip (PillGripHandle) drags the panel.
        isMovableByWindowBackground = false
        isMovable = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isReleasedWhenClosed = false
    }

    // Needed so the text field can take keyboard focus without activating the app.
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class PillPanelController: NSObject, NSWindowDelegate {
    /// v2: anchors saved by the old drag-anywhere behaviour (often accidental) are ignored, so the pill returns to center.
    private static let anchorKey = "pillAnchor.v2" // bottom-center in Cocoa global coords, set only via the grip

    private let panel = PillPanel()
    private let model: AppModel
    private let host: NSHostingView<PillDockView>
    private var cancellables = Set<AnyCancellable>()
    private var anchor: CGPoint
    private var slashMonitor: Any?

    init(model: AppModel) {
        self.model = model
        host = NSHostingView(rootView: PillDockView(model: model))
        UserDefaults.standard.removeObject(forKey: "pillAnchor")
        if let saved = UserDefaults.standard.array(forKey: Self.anchorKey) as? [Double], saved.count == 2 {
            anchor = CGPoint(x: saved[0], y: saved[1])
        } else {
            anchor = Self.defaultAnchor()
        }
        super.init()
        panel.contentView = host
        panel.delegate = self
        host.rootView = PillDockView(model: model, grip: PillGripActions(
            drag: { [weak self] event in self?.dragFromGrip(event) },
            reset: { [weak self] in self?.resetToBottomCenter() }))

        model.$sessionState
            .map(\.isActive)
            .removeDuplicates()
            .sink { [weak self] active in active ? self?.show() : self?.hide() }
            .store(in: &cancellables)

        // Re-fit when content size changes (drawer, notices, display picker appearing).
        Publishers.Merge4(
            model.$drawerOpen.map { _ in () },
            model.$notice.map { _ in () },
            model.$displays.map { _ in () },
            model.$voiceCaption.map(\.isVisible).removeDuplicates().map { _ in () }
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] in self?.fit(animated: true) }
        .store(in: &cancellables)

        // "/" focuses the pill input when the pill is key (SPEC §7.2).
        slashMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.panel, event.charactersIgnoringModifiers == "/",
                  !(self.panel.firstResponder is NSTextView) else { return event }
            self.focusInput()
            return nil
        }
    }

    func show() {
        fit(animated: false)
        panel.orderFrontRegardless()
    }

    func hide() {
        panel.orderOut(nil)
    }

    func focusInput() {
        panel.makeKey()
        // The SwiftUI TextField is the only text input in the panel; tabbing selects it.
        panel.selectNextKeyView(nil)
    }

    private func fit(animated: Bool) {
        // Let SwiftUI apply the state change before measuring.
        DispatchQueue.main.async { [self] in
            host.layoutSubtreeIfNeeded()
            let size = host.fittingSize
            var frame = CGRect(x: anchor.x - size.width / 2, y: anchor.y - 24, width: size.width, height: size.height)
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(anchor) }) ?? NSScreen.main {
                let visible = screen.visibleFrame
                frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
                frame.origin.y = min(max(frame.minY, visible.minY - 24), visible.maxY - frame.height)
            }
            panel.setFrame(frame, display: true, animate: animated && panel.isVisible)
        }
    }

    private static func defaultAnchor() -> CGPoint {
        let screen = NSScreen.main?.visibleFrame ?? .zero
        return CGPoint(x: screen.midX, y: screen.minY + 52)
    }

    // MARK: Grip

    /// Runs the system window-drag loop (returns on mouse-up), then remembers the new bottom-center anchor.
    private func dragFromGrip(_ event: NSEvent) {
        panel.isMovable = true
        panel.performDrag(with: event)
        panel.isMovable = false
        let frame = panel.frame
        anchor = CGPoint(x: frame.midX, y: frame.minY + 24)
        UserDefaults.standard.set([anchor.x, anchor.y], forKey: Self.anchorKey)
    }

    /// Double-click on the grip snaps back to bottom-center and forgets the custom position.
    private func resetToBottomCenter() {
        UserDefaults.standard.removeObject(forKey: Self.anchorKey)
        anchor = Self.defaultAnchor()
        fit(animated: true)
    }
}

/// Callbacks the SwiftUI grip uses to move the AppKit panel.
struct PillGripActions {
    var drag: (NSEvent) -> Void
    var reset: () -> Void
}

/// Tiny 2×3-dot grip at the pill's leading edge: the only place that can drag the pill.
struct PillGripHandle: NSViewRepresentable {
    let actions: PillGripActions?

    func makeNSView(context: Context) -> GripView {
        let view = GripView()
        view.actions = actions
        view.toolTip = "Drag to move · double-click to re-center"
        return view
    }

    func updateNSView(_ nsView: GripView, context: Context) {
        nsView.actions = actions
    }

    final class GripView: NSView {
        var actions: PillGripActions?

        override var intrinsicContentSize: NSSize { NSSize(width: 10, height: 20) }
        override var mouseDownCanMoveWindow: Bool { false }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .openHand)
        }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount >= 2 {
                actions?.reset()
            } else {
                NSCursor.closedHand.push()
                actions?.drag(event)
                NSCursor.pop()
            }
        }

        override func draw(_ dirtyRect: NSRect) {
            NSColor(white: 1, alpha: 0.28).setFill()
            let dot: CGFloat = 2.2
            let startY = bounds.midY - 5.5
            for row in 0..<3 {
                for col in 0..<2 {
                    let rect = NSRect(x: bounds.midX - 2.2 + CGFloat(col) * 4.4 - dot / 2,
                                      y: startY + CGFloat(row) * 4.4, width: dot, height: dot)
                    NSBezierPath(ovalIn: rect).fill()
                }
            }
        }
    }
}
