// ABOUTME: Global listen-only CGEventTap on a dedicated high-priority thread (SPEC §5.1, §8.1).
// ABOUTME: Ignores magic-tagged synthetic events; fires takeover (<5 ms) / Esc+Esc kill / Fn push-to-talk callbacks synchronously.

import CoreGraphics
import Foundation
import OpenDiveCore
import os

final class HumanOverrideTap: @unchecked Sendable {
    private let log = Logger(subsystem: "com.opendive.app", category: "tap")
    private let detector = TakeoverDetector()
    private let lock = NSLock()
    private var thread: Thread?
    private var runLoop: CFRunLoop?
    private var tap: CFMachPort?
    private var fnDown = false
    /// Quartz-global frames of OpenDive's own clickable windows (pill, drawer, chip). Guarded by `lock`.
    private var ownUIRects: [CGRect] = []
    /// The glide/drag the executor is posting right now, and when OpenDive last moved the cursor (diagnostics only).
    private var syntheticPath: SyntheticPath?
    private var lastSyntheticAt: TimeInterval?
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    /// Called on the tap thread. Must be fast and thread-safe.
    var onTakeover: ((OverrideKind) -> Void)?
    /// Called on the tap thread. Must be fast and thread-safe.
    var onEmergencyKill: (() -> Void)?
    /// Called on the tap thread when the Fn key is pressed/released (push-to-talk).
    var onPushToTalk: ((Bool) -> Void)?
    /// Every physical (non-synthetic, non-repeat) Esc press, on the tap thread. Used to silence speech instantly.
    var onEscape: (() -> Void)?

    private(set) var isInstalled = false

    // MARK: Arming (any thread)

    func setArming(mouseTakeover: Bool, kill: Bool, keyboardTakeover: Bool = false) {
        lock.withLock {
            detector.mouseTakeoverArmed = mouseTakeover
            detector.keyboardTakeoverArmed = keyboardTakeover
            detector.killArmed = kill
        }
    }

    /// Main thread pushes our interactive window frames here (~5 Hz) so the tap thread can exclude them cheaply.
    func setOwnUIRects(_ rects: [CGRect]) {
        lock.withLock { ownUIRects = rects }
    }

    func noteSyntheticCursor(at point: CGPoint) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.withLock {
            detector.noteSyntheticCursor(at: point)
            lastSyntheticAt = now
        }
    }

    /// Executor: a synthetic glide/drag from → to is starting (nil when it ends). Logged with any takeover it overlaps.
    func setSyntheticPath(from: CGPoint?, to: CGPoint?) {
        let path = from.flatMap { f in to.map { SyntheticPath(from: f, to: $0, startedAt: ProcessInfo.processInfo.systemUptime) } }
        lock.withLock { syntheticPath = path }
    }

    // MARK: Install

    /// Installs the tap on its own thread. Returns false if permission is missing (caller may retry later).
    @discardableResult
    func install() -> Bool {
        if isInstalled { return true }
        let mask = [CGEventType.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged,
                    .rightMouseDragged, .scrollWheel, .keyDown, .flagsChanged]
            .reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }

        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<HumanOverrideTap>.fromOpaque(userInfo).takeUnretainedValue()
            me.handle(type: type, event: event)
            return Unmanaged.passUnretained(event)
        }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                           eventsOfInterest: mask, callback: callback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            log.error("CGEventTap creation failed (Accessibility / Input Monitoring not granted)")
            return false
        }
        tap = port
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            guard let self, let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
                ready.signal()
                return
            }
            self.runLoop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "com.opendive.override-tap"
        thread.qualityOfService = .userInteractive
        self.thread = thread
        thread.start()
        ready.wait()
        isInstalled = true
        log.info("human override tap installed")
        return true
    }

    func uninstall() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let runLoop { CFRunLoopStop(runLoop) }
        tap = nil
        runLoop = nil
        thread = nil
        isInstalled = false
    }

    // MARK: Event handling (tap thread)

    private func handle(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            log.info("tap re-enabled after \(type == .tapDisabledByTimeout ? "timeout" : "user input", privacy: .public)")
            Flight.rec("tap", "reenabled", ["after": .string(type == .tapDisabledByTimeout ? "timeout" : "user_input")])
            return
        }
        let userData = event.getIntegerValueField(.eventSourceUserData)

        if type == .flagsChanged {
            guard !SyntheticEventTag.isSynthetic(userData: userData) else { return }
            let down = event.flags.contains(.maskSecondaryFn)
            if down != fnDown {
                fnDown = down
                Flight.rec("tap", "ptt", ["down": .bool(down)])
                onPushToTalk?(down)
            }
            return
        }

        let kind: ObservedInputEvent.Kind
        switch type {
        case .mouseMoved: kind = .mouseMoved
        case .leftMouseDragged, .rightMouseDragged: kind = .mouseDragged
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: kind = .mouseDown
        case .scrollWheel: kind = .scrollWheel
        case .keyDown:
            kind = .keyDown(keyCode: UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)),
                            isAutorepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        default: kind = .other
        }
        if case .keyDown(let keyCode, let isAutorepeat) = kind, keyCode == 53, !isAutorepeat,
           !SyntheticEventTag.isSynthetic(userData: userData) {
            onEscape?()
        }
        let location = event.location
        let now = ProcessInfo.processInfo.systemUptime
        let (decision, ownUI, armed, anchor, path, lastSynthetic) = lock.withLock {
            () -> (TakeoverDecision, Bool, Bool, CGPoint?, SyntheticPath?, TimeInterval?) in
            let ownUI = ownUIRects.contains { $0.contains(location) }
            let observed = ObservedInputEvent(kind: kind, location: location, userData: userData, timestamp: now, insideOwnUI: ownUI)
            let anchor = detector.referencePoint // before process() re-anchors
            return (detector.process(observed), ownUI, detector.mouseTakeoverArmed, anchor, syntheticPath, lastSyntheticAt)
        }
        // Physical clicks are recorded with the own-UI decision; moves/keys only when they trigger something (never
        // which key the user pressed).
        if case .mouseDown = kind, !SyntheticEventTag.isSynthetic(userData: userData) {
            Flight.rec("tap", "physical_click", ["at": Flight.point(location), "inside_own_ui": .bool(ownUI),
                                                 "takeover_armed": .bool(armed), "decision": .string("\(decision)")])
        }
        if case .none = decision {} else {
            // Forensics only on a decision (rare): who posted the event and how it relates to our own glide.
            var data: [String: JSONValue] = ["decision": .string("\(decision)"), "kind": .string(Self.kindName(kind)),
                                             "at": Flight.point(location), "inside_own_ui": .bool(ownUI)]
            let forensics = TakeoverForensics.record(
                location: location, userData: userData, sourcePid: event.getIntegerValueField(.eventSourceUnixProcessID),
                ownPid: ownPID, sourceStateId: event.getIntegerValueField(.eventSourceStateID),
                delta: CGVector(dx: Double(event.getIntegerValueField(.mouseEventDeltaX)),
                                dy: Double(event.getIntegerValueField(.mouseEventDeltaY))),
                anchor: anchor, path: path, lastSyntheticAt: lastSynthetic, now: now)
            data.merge(forensics) { current, _ in current }
            Flight.rec("tap", "decision", data)
        }
        switch decision {
        case .none: break
        case .takeover(let overrideKind):
            lock.withLock {
                detector.mouseTakeoverArmed = false
                detector.keyboardTakeoverArmed = false
            }
            onTakeover?(overrideKind)
        case .emergencyKill:
            lock.withLock {
                detector.mouseTakeoverArmed = false
                detector.keyboardTakeoverArmed = false
                detector.killArmed = false
            }
            onEmergencyKill?()
        }
    }

    private static func kindName(_ kind: ObservedInputEvent.Kind) -> String {
        switch kind {
        case .mouseMoved: return "mouse_move"
        case .mouseDragged: return "mouse_drag"
        case .mouseDown: return "mouse_click"
        case .scrollWheel: return "scroll"
        case .keyDown: return "key" // key identity deliberately not recorded
        default: return "other"
        }
    }
}
