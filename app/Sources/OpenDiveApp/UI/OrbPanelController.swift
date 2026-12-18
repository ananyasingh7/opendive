// ABOUTME: Hosts the orb in a fixed-size non-activating panel whose frame changes ONLY on user drag / restore / lost display,
// ABOUTME: plus separate caption and control panels laid out around it (OrbGeometry) — so nothing can snap the orb back.

import AppKit
import Combine
import OpenDiveCore
import SwiftUI

final class OrbPanel: NSPanel {
    private let allowsKey: Bool

    init(allowsKey: Bool) {
        self.allowsKey = allowsKey
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .statusBar
        sharingType = .none // never in OpenDive's own screenshots
        isMovableByWindowBackground = false
        isMovable = false // the controller moves it; AppKit must never re-position it
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isReleasedWhenClosed = false
        animationBehavior = .none
    }

    // Only the controls panel takes keyboard focus (its text field), without activating the app.
    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }
    // Never let AppKit nudge a panel back on screen: placement is OrbGeometry's job.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// Hover flag read by the renderer every frame (kept out of SwiftUI state so hovering never re-renders the tree).
final class OrbHoverState {
    var hovering = false
}

/// Mouse surface for the orb: circular hit area, press / drag / click / right-click / hover.
final class OrbHitView: NSView {
    var onPress: (() -> Bool)?            // returns true when the press was consumed (speech interrupted)
    var onDrag: ((CGVector) -> Void)?     // total pointer travel since mouse-down, screen points
    var onDragEnded: (() -> Void)?
    var onClick: (() -> Void)?
    var onSecondaryClick: (() -> Void)?
    var onHover: ((Bool) -> Void)?

    private var downAt: CGPoint?
    private var dragging = false
    private var consumed = false
    private var tracking: NSTrackingArea?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func insideSphere(_ pointInSelf: CGPoint) -> Bool {
        let dx = pointInSelf.x - bounds.midX, dy = pointInSelf.y - bounds.midY
        return (dx * dx + dy * dy).squareRoot() <= OrbGeometry.orbRadius + 2
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let superview else { return nil }
        return insideSphere(convert(point, from: superview)) ? self : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds.insetBy(dx: bounds.width / 2 - OrbGeometry.orbRadius, dy: bounds.height / 2 - OrbGeometry.orbRadius),
                                  options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func resetCursorRects() {
        addCursorRect(bounds.insetBy(dx: bounds.width / 2 - OrbGeometry.orbRadius, dy: bounds.height / 2 - OrbGeometry.orbRadius),
                      cursor: .pointingHand)
    }

    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            onSecondaryClick?()
            downAt = nil
            return
        }
        downAt = NSEvent.mouseLocation
        dragging = false
        // Speaking: the press itself silences OpenDive (no waiting for mouse-up).
        consumed = onPress?() ?? false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let downAt else { return }
        let now = NSEvent.mouseLocation
        let delta = CGVector(dx: now.x - downAt.x, dy: now.y - downAt.y)
        if !dragging, OrbClickPolicy.isDrag(dx: delta.dx, dy: delta.dy) {
            dragging = true
            NSCursor.closedHand.push()
        }
        if dragging { onDrag?(delta) }
    }

    override func mouseUp(with event: NSEvent) {
        defer { downAt = nil; dragging = false; consumed = false }
        guard downAt != nil else { return }
        if dragging {
            NSCursor.pop()
            onDragEnded?()
        } else if !consumed {
            onClick?()
        }
    }

    override func rightMouseDown(with event: NSEvent) { onSecondaryClick?() }
}

@MainActor
final class OrbPanelController: NSObject {
    private static let legacyPillAnchorKey = "pillAnchor.v2"
    /// Hovering this long over the orb opens the controls (not while speaking or dragging).
    private static let hoverOpenDelay: TimeInterval = 0.7
    /// Hover-opened controls close once the pointer has been away from orb + controls this long.
    private static let hoverCloseDelay: TimeInterval = 0.9

    private let model: AppModel
    private let settings: SettingsStore
    private let store: OrbAnchorStore
    private let orbPanel = OrbPanel(allowsKey: false)
    private let captionPanel = OrbPanel(allowsKey: false)
    private let controlsPanel = OrbPanel(allowsKey: true)
    private let hitView = OrbHitView()
    private let hover = OrbHoverState()
    private let orbHost: NSHostingView<OrbView>
    private let orbInput: () -> OrbFrameInput
    private let captionHost: NSHostingView<OrbCaptionView>
    private let controlsHost: NSHostingView<OrbControlsView>

    private var book: OrbAnchorBook
    private(set) var center: CGPoint
    private var dragStartCenter: CGPoint?
    private var hoverOpenWork: DispatchWorkItem?
    private var hoverOpened = false
    private var awayCheck: Timer?
    private var awaySince: Date?
    private var cancellables = Set<AnyCancellable>()
    private var monitors: [Any] = []

    init(model: AppModel, settings: SettingsStore, openSettings: @escaping () -> Void, store: OrbAnchorStore = OrbAnchorStore()) {
        self.model = model
        self.settings = settings
        self.store = store
        let hover = self.hover
        let input: () -> OrbFrameInput = { [weak model] in
            guard let model else { return OrbFrameInput(mood: .idle, level: 0, pulse: 0, hovering: false) }
            let accents = model.orbAccents
            return OrbFrameInput(mood: model.orbMood, level: model.orbAudioLevel(), pulse: model.orbPulse, hovering: hover.hovering,
                                 ttsMuted: !model.settings.ttsEnabled, activeJobs: accents.activeJobs,
                                 jobProgress: accents.jobProgress, lockout: model.jobs.lockoutUntilMs != nil)
        }
        orbInput = input
        orbHost = NSHostingView(rootView: OrbView(input: input))
        captionHost = NSHostingView(rootView: OrbCaptionView(model: model))
        controlsHost = NSHostingView(rootView: OrbControlsView(model: model, settings: settings, openSettings: openSettings))
        book = store.load()
        Self.migrateLegacyPillAnchor(into: &book, store: store)
        center = OrbGeometry.resolveCenter(book: book, screens: Self.screens(), defaultScreen: Self.defaultScreen())
        super.init()

        let side = OrbGeometry.panelSide
        let container = NSView(frame: CGRect(x: 0, y: 0, width: side, height: side))
        orbHost.frame = container.bounds
        orbHost.autoresizingMask = [.width, .height]
        hitView.frame = container.bounds
        hitView.autoresizingMask = [.width, .height]
        container.addSubview(orbHost)
        container.addSubview(hitView)
        orbPanel.contentView = container
        orbPanel.setFrame(OrbGeometry.orbFrame(center: center), display: false)

        captionPanel.contentView = captionHost
        captionPanel.ignoresMouseEvents = true
        controlsPanel.contentView = controlsHost
        wireHitView()
        wireModel()
        wireMonitors()
        Flight.rec("orb", "restored", ["center": Flight.point(center), "display": .of(book.lastDisplayKey)])
        updateVisibility()
    }

    // MARK: Model → panels

    private func wireModel() {
        model.$sessionState.map(\.isActive).removeDuplicates()
            .combineLatest(settings.$showOrbWhenIdle.removeDuplicates())
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in self?.updateVisibility() }
            .store(in: &cancellables)
        // Autonomous runs / takeover lockout may need the orb while the standby orb is hidden. Visibility only:
        // nothing here touches the orb's frame, so a wake never moves it from where the user dragged it.
        model.$orbAccents.map { _ in () }
            .receive(on: RunLoop.main)
            .sink { [weak self] in
                guard let self else { return }
                if self.orbShouldShow != self.orbPanel.isVisible { self.updateVisibility() }
                self.refreshCaption()
            }
            .store(in: &cancellables)

        // Attachments only: none of these ever touch the orb panel's frame.
        Publishers.Merge(model.$voiceCaption.map { _ in () }, model.$notice.map { _ in () })
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.refreshCaption() }
            .store(in: &cancellables)

        model.$controlsOpen.removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] open in self?.setControls(open: open) }
            .store(in: &cancellables)

        Publishers.Merge3(model.$drawerOpen.map { _ in () }, model.$displays.map { _ in () }, model.$sessionState.map { _ in () })
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.relayoutSoon() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.screensChanged() }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification, object: controlsPanel)
            .sink { [weak self] _ in self?.pinControls() }
            .store(in: &cancellables)
    }

    private var orbShouldShow: Bool {
        AutonomousRunPolicy.orbVisible(sessionActive: model.sessionState.isActive, showWhenIdle: settings.showOrbWhenIdle,
                                       autonomousActive: model.orbNeedsAttention)
    }

    private func updateVisibility() {
        if orbShouldShow {
            if !orbPanel.isVisible { orbHost.rootView = OrbView(input: orbInput, running: true) }
            orbPanel.orderFrontRegardless()
            refreshCaption()
            if model.controlsOpen { setControls(open: true) }
        } else {
            model.controlsOpen = false
            orbHost.rootView = OrbView(input: orbInput, running: false) // no frames while hidden
            orbPanel.orderOut(nil)
            captionPanel.orderOut(nil)
            controlsPanel.orderOut(nil)
        }
    }

    private func refreshCaption() {
        guard orbShouldShow, OrbCaptionView.isVisible(model) else {
            captionPanel.orderOut(nil)
            return
        }
        // Clickable only while a turn-end notice (with its dismiss button) is up; otherwise clicks pass through.
        captionPanel.ignoresMouseEvents = model.notice != nil || !model.voiceCaption.isTurnEndNotice
        relayoutSoon()
        captionPanel.orderFrontRegardless()
    }

    private func setControls(open: Bool) {
        if open, orbShouldShow {
            relayoutNow()
            controlsPanel.orderFrontRegardless()
            if !hoverOpened { controlsPanel.makeKey() } // typed / right-click open: ready for a command
            startAwayCheck()
        } else {
            controlsPanel.orderOut(nil)
            hoverOpened = false
            stopAwayCheck()
            if !open, model.controlsOpen { model.controlsOpen = false }
        }
    }

    /// SwiftUI needs a turn to apply state before its fitting size is right.
    private func relayoutSoon() {
        DispatchQueue.main.async { [weak self] in self?.relayoutNow() }
    }

    /// Positions caption + controls around the current center. Deliberately never calls setFrame on `orbPanel`.
    private func relayoutNow() {
        captionHost.layoutSubtreeIfNeeded()
        controlsHost.layoutSubtreeIfNeeded()
        let captionSize = captionPanel.isVisible || OrbCaptionView.isVisible(model) ? captionHost.fittingSize : nil
        let controlsSize = model.controlsOpen ? controlsHost.fittingSize : nil
        let layout = OrbGeometry.layout(center: center, caption: captionSize, popover: controlsSize, screens: Self.screens())
        if let frame = layout.captionFrame { captionPanel.setFrame(frame.integral, display: true) }
        if let frame = layout.popoverFrame { controlsPanel.setFrame(frame.integral, display: true) }
    }

    // MARK: Orb interaction

    private func wireHitView() {
        hitView.onPress = { [weak self] in
            guard let self, self.model.isSpeakingNow else { return false }
            self.model.interruptSpeech(reason: .userClick)
            return true
        }
        hitView.onDrag = { [weak self] delta in
            guard let self else { return }
            if self.dragStartCenter == nil {
                self.dragStartCenter = self.center
                self.cancelHoverOpen()
            }
            guard let start = self.dragStartCenter else { return }
            self.moveOrb(to: CGPoint(x: start.x + delta.dx, y: start.y + delta.dy))
        }
        hitView.onDragEnded = { [weak self] in
            guard let self else { return }
            self.dragStartCenter = nil
            // Persist exactly where the user let go — the only place the stored position ever changes.
            self.book.record(center: self.center, screens: Self.screens())
            self.store.save(self.book)
            Flight.rec("orb", "moved", ["center": Flight.point(self.center), "display": .of(self.book.lastDisplayKey)])
        }
        hitView.onClick = { [weak self] in
            guard let self else { return }
            self.cancelHoverOpen()
            if self.hoverOpened, self.model.controlsOpen {
                self.pinControls() // the click "keeps" hover-opened controls instead of closing them
                self.controlsPanel.makeKey()
                return
            }
            self.model.orbClicked()
        }
        hitView.onSecondaryClick = { [weak self] in
            guard let self else { return }
            self.cancelHoverOpen()
            self.hoverOpened = false
            self.model.controlsOpen.toggle()
        }
        hitView.onHover = { [weak self] inside in
            guard let self else { return }
            self.hover.hovering = inside
            if inside { self.scheduleHoverOpen() } else { self.cancelHoverOpen() }
        }
    }

    /// The only runtime writer of the orb's frame besides restore and lost-display rescue.
    private func moveOrb(to newCenter: CGPoint) {
        center = newCenter
        orbPanel.setFrameOrigin(OrbGeometry.orbFrame(center: newCenter).origin)
        relayoutNow()
    }

    private func screensChanged() {
        guard let rescued = OrbGeometry.relocationIfOffScreen(center: center, book: book, screens: Self.screens(),
                                                              defaultScreen: Self.defaultScreen()) else {
            relayoutSoon()
            return
        }
        // Not persisted: when the user's display returns, the orb returns to their spot on it.
        Flight.rec("orb", "rescued", ["from": Flight.point(center), "to": Flight.point(rescued)])
        moveOrb(to: rescued)
    }

    // MARK: Hover open / close

    private func scheduleHoverOpen() {
        guard !model.controlsOpen else { return }
        hoverOpenWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.hover.hovering, self.dragStartCenter == nil, !self.model.controlsOpen,
                  !self.model.isSpeakingNow else { return }
            self.hoverOpened = true
            self.model.controlsOpen = true
        }
        hoverOpenWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hoverOpenDelay, execute: work)
    }

    private func cancelHoverOpen() {
        hoverOpenWork?.cancel()
        hoverOpenWork = nil
    }

    private func pinControls() {
        hoverOpened = false
    }

    /// Hover-opened controls close when the pointer wanders off; pinned ones stay until Esc / click-away / toggle.
    private func startAwayCheck() {
        stopAwayCheck()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkPointerAway() }
        }
        RunLoop.main.add(timer, forMode: .common)
        awayCheck = timer
    }

    private func stopAwayCheck() {
        awayCheck?.invalidate()
        awayCheck = nil
        awaySince = nil
    }

    private func checkPointerAway() {
        guard hoverOpened, model.controlsOpen else { return }
        let mouse = NSEvent.mouseLocation
        let disc = CGRect(x: center.x - OrbGeometry.orbRadius, y: center.y - OrbGeometry.orbRadius,
                          width: OrbGeometry.orbDiameter, height: OrbGeometry.orbDiameter).insetBy(dx: -10, dy: -10)
        if disc.contains(mouse) || controlsPanel.frame.insetBy(dx: -12, dy: -12).contains(mouse) {
            awaySince = nil
            return
        }
        let since = awaySince ?? Date()
        awaySince = since
        if Date().timeIntervalSince(since) >= Self.hoverCloseDelay { model.controlsOpen = false }
    }

    private func wireMonitors() {
        // Esc in the controls closes them (Esc while speaking is handled globally by the override tap).
        if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            guard let self, event.window === self.controlsPanel, event.keyCode == 53 else { return event }
            self.model.controlsOpen = false
            return nil
        }) { monitors.append(local) }
        // Clicking anywhere in another app dismisses the controls.
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: { [weak self] _ in
            Task { @MainActor in
                guard let self, self.model.controlsOpen else { return }
                self.model.controlsOpen = false
            }
        }) { monitors.append(global) }
    }

    /// Menu / hotkey: open the controls with the command field focused.
    func focusInput() {
        hoverOpened = false
        model.controlsOpen = true
        controlsPanel.makeKey()
    }

    /// Settings "Reset orb position": forget every saved spot and return to the default.
    func resetPosition() {
        store.reset()
        book = OrbAnchorBook()
        moveOrb(to: OrbGeometry.resolveCenter(book: book, screens: Self.screens(), defaultScreen: Self.defaultScreen()))
        Flight.rec("orb", "reset", ["center": Flight.point(center)])
    }

    // MARK: Screens

    static func screens() -> [OrbScreen] {
        NSScreen.screens.map(orbScreen)
    }

    static func defaultScreen() -> OrbScreen? {
        (NSScreen.main ?? NSScreen.screens.first).map(orbScreen)
    }

    private static func orbScreen(_ screen: NSScreen) -> OrbScreen {
        OrbScreen(key: key(for: screen), frame: screen.frame, visibleFrame: screen.visibleFrame)
    }

    /// Stable per-monitor key (CoreGraphics display UUID survives re-arrangement and reconnects).
    private static func key(for screen: NSScreen) -> String {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return "name:\(screen.localizedName)"
        }
        let id = CGDirectDisplayID(number.uint32Value)
        if let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(), let string = CFUUIDCreateString(nil, uuid) {
            return string as String
        }
        return "display:\(id)"
    }

    /// v0.0.1 users who parked the pill keep roughly that spot for the orb (the pill's bottom-center anchor).
    private static func migrateLegacyPillAnchor(into book: inout OrbAnchorBook, store: OrbAnchorStore) {
        let defaults = UserDefaults.standard
        defer { defaults.removeObject(forKey: legacyPillAnchorKey) }
        guard book.lastDisplayKey == nil, let saved = defaults.array(forKey: legacyPillAnchorKey) as? [Double], saved.count == 2
        else { return }
        let center = CGPoint(x: saved[0], y: saved[1] + 24)
        guard OrbGeometry.screen(containing: center, in: screens()) != nil else { return }
        book.record(center: center, screens: screens())
        store.save(book)
    }
}
