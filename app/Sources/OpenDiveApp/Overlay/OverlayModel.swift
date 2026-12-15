// ABOUTME: Observable state for the full-screen overlay: glow accent, AI cursor, click ripples, annotations (with TTL fade).
// ABOUTME: All coordinates are converted to display-local points of the captured display before reaching the views.

import Combine
import Foundation
import OpenDiveCore
import SwiftUI
import os

struct Ripple: Identifiable, Equatable {
    let id = UUID()
    let point: CGPoint
    let color: Color
    let double: Bool
}

@MainActor
final class OverlayModel: ObservableObject {
    private let log = Logger(subsystem: "com.opendive.app", category: "overlay")

    @Published var displayID: CGDirectDisplayID?
    @Published var mapper = CoordinateMapper(displayBounds: .zero)
    @Published var sessionState: SessionState = .idle
    @Published var mode: SessionMode = .act
    @Published var fastest = false

    @Published private(set) var cursorPoint: CGPoint?
    @Published private(set) var cursorVisible = false
    @Published private(set) var ripples: [Ripple] = []
    @Published private(set) var annotations = AnnotationStore()

    private var expiryTimer: Timer?
    private var cursorHideWork: DispatchWorkItem?

    var glowVisible: Bool { sessionState.isActive }

    var glowColor: Color {
        // Guide mode tints the listening glow amber so the hard lock is always visible.
        if mode == .guide, sessionState == .listening || sessionState == .thinking { return Theme.guide }
        return Theme.accent(sessionState.accent)
    }

    func setDisplay(_ display: DisplayInfo) {
        displayID = display.id
        mapper = display.mapper
    }

    // MARK: Cursor & ripples

    /// `point` is Quartz global.
    func cursorMoved(to point: CGPoint) {
        guard mode == .act, mapper.contains(point) else { return }
        let n = mapper.normalized(point)
        cursorPoint = mapper.localPoint(nx: Double(n.x), ny: Double(n.y))
        cursorVisible = true
        scheduleCursorHide()
    }

    func click(at point: CGPoint, button: String, clicks: Int) {
        guard mapper.contains(point) else { return }
        let local = mapper.surfaceLocal(point)
        let color = button.lowercased() == "right" ? Color(hex: 0x8B5CF6) : Theme.listen
        let ripple = Ripple(point: local, color: color, double: clicks >= 2)
        ripples.append(ripple)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.ripples.removeAll { $0.id == ripple.id }
        }
    }

    private func scheduleCursorHide() {
        cursorHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.sessionState != .acting else { return }
            self.cursorVisible = false
        }
        cursorHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    func hideCursor() {
        cursorVisible = false
    }

    // MARK: Annotations

    func apply(_ command: OverlayCommandPayload) {
        Flight.rec("overlay", "command", payload: command, extra: ["mapper_region": Flight.rect(mapper.displayBounds)])
        switch command.op {
        case "add", "update":
            guard let payload = command.annotation else { return }
            do {
                let annotation = try Annotation.decode(payload, now: ProcessInfo.processInfo.systemUptime)
                withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) { annotations.upsert(annotation) }
                rescheduleExpiry()
            } catch {
                log.error("bad annotation \(payload.id, privacy: .public): \(String(describing: error), privacy: .public)")
                Flight.rec("overlay", "bad_annotation", ["id": .string(payload.id), "error": .string(String(describing: error))])
            }
        case "clear":
            clear(ids: command.ids ?? [])
        default:
            log.error("unknown overlay op \(command.op, privacy: .public)")
            Flight.rec("overlay", "unknown_op", ["op": .string(command.op)])
        }
    }

    func clear(ids: [String] = []) {
        withAnimation(.easeOut(duration: 0.22)) { annotations.clear(ids: ids) }
        rescheduleExpiry()
    }

    /// Kill path: drop everything instantly (no fade) so the screen is clean within one frame.
    func resetAll() {
        Flight.rec("overlay", "reset_all", [:])
        annotations.clear(ids: [])
        ripples.removeAll()
        cursorVisible = false
        expiryTimer?.invalidate()
    }

    private func rescheduleExpiry() {
        expiryTimer?.invalidate()
        guard let next = annotations.nextExpiry else { return }
        let delay = max(0.01, next - ProcessInfo.processInfo.systemUptime)
        expiryTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                withAnimation(.easeOut(duration: 0.35)) {
                    _ = self.annotations.expire(now: ProcessInfo.processInfo.systemUptime)
                }
                self.rescheduleExpiry()
            }
        }
    }
}
