// ABOUTME: The clickable "Paused — speak a command or click Resume" chip shown in PAUSED_USER_TAKEOVER.
// ABOUTME: Safety countdown / confirmation HUDs were removed by product decision: Act mode runs autonomously.

import AppKit
import OpenDiveCore
import SwiftUI

/// Non-activating floating panel that can receive clicks without stealing focus from the user's app.
final class HUDPanel: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .screenSaver
        sharingType = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        animationBehavior = .utilityWindow
    }

    override var canBecomeKey: Bool { true }
}

struct TakeoverChipView: View {
    let onResume: () -> Void
    let onEnd: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Circle().fill(Theme.guide).frame(width: 7, height: 7)
            Text("Paused — speak a command or click Resume")
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.textPrimary)
            Button("Resume", action: onResume).buttonStyle(.graphite(.primary, height: 24))
            Button("End", action: onEnd).buttonStyle(.graphite(.ghost, height: 24))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.chrome))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.guide.opacity(0.55), lineWidth: 1))
        .shadow(color: .black.opacity(0.48), radius: 16, y: 12)
        .padding(24)
        .fixedSize()
    }
}

@MainActor
final class TakeoverChipController {
    private let chipPanel = HUDPanel()

    var onResume: (() -> Void)?
    var onEnd: (() -> Void)?

    func show(on display: DisplayInfo?) {
        let host = NSHostingView(rootView: TakeoverChipView(
            onResume: { [weak self] in self?.onResume?() },
            onEnd: { [weak self] in self?.onEnd?() }))
        let size = host.fittingSize
        chipPanel.contentView = host
        chipPanel.setContentSize(size)
        let screen = display?.cocoaFrame ?? NSScreen.main?.frame ?? .zero
        let menuBarInset: CGFloat = 28
        chipPanel.setFrameOrigin(CGPoint(x: screen.midX - size.width / 2, y: screen.maxY - menuBarInset - size.height + 8))
        chipPanel.orderFrontRegardless()
    }

    func hide() {
        chipPanel.orderOut(nil)
    }
}
