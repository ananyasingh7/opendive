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

    /// Called on the tap thread. Must be fast and thread-safe.
    var onTakeover: ((OverrideKind) -> Void)?
    /// Called on the tap thread. Must be fast and thread-safe.
    var onEmergencyKill: (() -> Void)?
    /// Called on the tap thread when the Fn key is pressed/released (push-to-talk).
    var onPushToTalk: ((Bool) -> Void)?

    private(set) var isInstalled = false

    // MARK: Arming (any thread)

    func setArming(mouseTakeover: Bool, kill: Bool) {
        lock.withLock {
            detector.mouseTakeoverArmed = mouseTakeover
            detector.killArmed = kill
        }
    }

    /// Main thread pushes our interactive window frames here (~5 Hz) so the tap thread can exclude them cheaply.
    func setOwnUIRects(_ rects: [CGRect]) {
        lock.withLock { ownUIRects = rects }
    }

    func noteSyntheticCursor(at point: CGPoint) {
        lock.withLock { detector.noteSyntheticCursor(at: point) }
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
            return
        }
        let userData = event.getIntegerValueField(.eventSourceUserData)

        if type == .flagsChanged {
            guard !SyntheticEventTag.isSynthetic(userData: userData) else { return }
            let down = event.flags.contains(.maskSecondaryFn)
            if down != fnDown {
                fnDown = down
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
        let location = event.location
        let decision = lock.withLock { () -> TakeoverDecision in
            let ownUI = ownUIRects.contains { $0.contains(location) }
            let observed = ObservedInputEvent(kind: kind, location: location, userData: userData,
                                              timestamp: ProcessInfo.processInfo.systemUptime, insideOwnUI: ownUI)
            return detector.process(observed)
        }
        switch decision {
        case .none: break
        case .takeover(let overrideKind):
            lock.withLock { detector.mouseTakeoverArmed = false }
            onTakeover?(overrideKind)
        case .emergencyKill:
            lock.withLock {
                detector.mouseTakeoverArmed = false
                detector.killArmed = false
            }
            onEmergencyKill?()
        }
    }
}
