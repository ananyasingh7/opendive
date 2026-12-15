// ABOUTME: Hot ScreenCaptureKit display stream (SPEC §4.1) excluding every OpenDive.app window: 60 fps cap, viewport
// ABOUTME: `sourceRect` coverage, compositor display times, 2-frame RAM ring, diff gate and frame listeners (reactive engine).

import CoreMedia
import CoreVideo
import Foundation
import OpenDiveCore
import ScreenCaptureKit
import os

/// A captured frame retained in RAM only. Never written to disk.
struct CapturedFrame: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let capturedAt: Date
    /// When the sample handler received the frame (monotonic ns).
    let receivedNs: UInt64
    /// Compositor display time of the frame (`SCStreamFrameInfo.displayTime`, monotonic ns).
    let displayNs: UInt64
    /// Quartz global rect this buffer covers (the whole display, or the viewport `sourceRect`).
    let coveredRect: CGRect
    let thumbnail: LuminanceThumbnail
    let seq: UInt64

    /// Latest time the frame's content can have been composed: `displayTime` is the *scheduled* presentation vsync
    /// (live: 6–13 ms after delivery at 60/120 fps), so freshness uses whichever came first.
    var contentNs: UInt64 { min(displayNs, receivedNs) }

    var pixelSize: CGSize { CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer)) }
}

final class ScreenCaptureEngine: NSObject, @unchecked Sendable {
    static let defaultFPS = 60

    private let log = Logger(subsystem: "com.opendive.app", category: "capture")
    private let sampleQueue = DispatchQueue(label: "com.opendive.capture.samples", qos: .userInteractive)
    private let lock = NSLock()

    private var stream: SCStream?
    private var configuration: SCStreamConfiguration?
    private var ring: [CapturedFrame] = [] // newest last, max 2
    private var diffGate = PerceptualDiffGate()
    /// Recent luminance thumbnails (~2.3 KB each) for "how much changed since T" queries.
    private var thumbnailHistory: [(at: Date, thumbnail: LuminanceThumbnail)] = []
    private var lastChangeAt = Date.distantPast
    private var seq: UInt64 = 0
    private struct Waiter {
        let token: UUID
        let afterNs: UInt64
        /// Compare against receive time (legacy Date waits) instead of compositor display time.
        let byReceiveTime: Bool
        let continuation: CheckedContinuation<CapturedFrame?, Never>
    }

    private var waiters: [Waiter] = []
    private var listeners: [UUID: (CapturedFrame) -> Void] = [:] {
        didSet { listenerSnapshot = Array(listeners.values) }
    }
    /// Rebuilt only when listeners change, so the 60 fps sample handler copies a reference instead of a new array.
    private var listenerSnapshot: [(CapturedFrame) -> Void] = []
    private(set) var displayID: CGDirectDisplayID?
    private(set) var fps = ScreenCaptureEngine.defaultFPS
    /// Display bounds (Quartz) of the running stream.
    private(set) var displayBounds: CGRect = .zero
    /// Current coverage, the previous one, and when the current one took effect (monotonic ns).
    private var coverage: CGRect = .zero
    private var previousCoverage: CGRect = .zero
    private var coverageAppliedNs: UInt64 = 0
    private var droppedGeometry = 0

    /// Called on the sample queue whenever the diff gate reports a meaningful change.
    var onVisualChange: ((Date) -> Void)?

    var isRunning: Bool { lock.withLock { stream != nil } }
    var lastVisualChange: Date { lock.withLock { lastChangeAt } }
    var latestFrame: CapturedFrame? { lock.withLock { ring.last } }
    var currentCoverage: CGRect { lock.withLock { coverage } }
    var frameInterval: TimeInterval { 1.0 / Double(max(1, lock.withLock { fps })) }

    // MARK: Lifecycle

    /// - Parameters:
    ///   - fps: Stream frame-rate cap (SCStream only delivers frames on change, so a higher cap costs nothing when idle).
    ///   - includeOwnWindows: Bench only (`--perf-bench` arena): production always excludes OpenDive's own windows.
    func start(displayID: CGDirectDisplayID, fps: Int = ScreenCaptureEngine.defaultFPS, includeOwnWindows: Bool = false) async throws {
        await stop()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw NSError(domain: "OpenDive.Capture", code: 1, userInfo: [NSLocalizedDescriptionKey: "Display \(displayID) not available"])
        }
        // Exclude OpenDive itself so overlays, pill, drawer and HUDs never reach the model.
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownBundle = Bundle.main.bundleIdentifier
        let excluded = includeOwnWindows ? [] : content.applications.filter {
            $0.processID == ownPID || ($0.bundleIdentifier == ownBundle && ownBundle != nil)
        }
        let filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])

        let config = SCStreamConfiguration()
        // Capture at logical resolution: frames are downscaled to ≤1440 px anyway, so Retina pixels are wasted work.
        config.width = display.width
        config.height = display.height
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, fps)))
        config.queueDepth = 5
        config.showsCursor = true
        config.capturesAudio = false

        let bounds = CGDisplayBounds(displayID)
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try await stream.startCapture()
        lock.withLock {
            self.stream = stream
            self.configuration = config
            self.displayID = displayID
            self.fps = fps
            self.displayBounds = bounds
            self.coverage = bounds
            self.previousCoverage = bounds
            self.coverageAppliedNs = 0
            self.ring.removeAll()
            self.thumbnailHistory.removeAll()
            self.diffGate.reset()
        }
        log.info("capture started display=\(displayID) \(display.width)x\(display.height) fps=\(fps)")
    }

    func stop() async {
        let current: SCStream? = lock.withLock {
            let s = stream
            stream = nil
            configuration = nil
            ring.removeAll()
            return s
        }
        if let current {
            try? await current.stopCapture()
        }
        resumeWaiters(with: nil)
    }

    /// Restricts the stream to `rect` (Quartz global, clipped to the display) via `sourceRect`, or the whole display
    /// for nil. Halves the per-frame buffer on an ultrawide (5120×1440 → 2589×1440). Returns false if not applied.
    @discardableResult
    func setCoverage(_ rect: CGRect?) async -> Bool {
        let (stream, config, bounds, current): (SCStream?, SCStreamConfiguration?, CGRect, CGRect) = lock.withLock {
            (self.stream, self.configuration, self.displayBounds, self.coverage)
        }
        guard let stream, let config, !bounds.isEmpty else { return false }
        let target = (rect ?? bounds).integral.intersection(bounds)
        guard !target.isNull, target.width >= 16, target.height >= 16 else { return false }
        if target == current { return true }
        let isFull = target == bounds
        config.sourceRect = isFull ? .null : CGRect(x: target.minX - bounds.minX, y: target.minY - bounds.minY,
                                                    width: target.width, height: target.height)
        config.width = Int(target.width)
        config.height = Int(target.height)
        do {
            try await stream.updateConfiguration(config)
        } catch {
            log.error("sourceRect update failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
        lock.withLock {
            previousCoverage = coverage
            coverage = target
            coverageAppliedNs = MachClock.nowNs()
            diffGate.reset()
            thumbnailHistory.removeAll()
        }
        Flight.rec("capture", "coverage", ["rect": Flight.rect(target), "full_display": .bool(isFull)])
        return true
    }

    /// Returns the first frame captured after `date`, or the latest frame after `timeout`.
    /// SCStream delivers no frames while the screen is static, so a timeout is the normal "unchanged" path.
    func frame(capturedAfter date: Date, timeout: TimeInterval) async -> CapturedFrame? {
        await frame(after: MachClock.ns(for: date), byReceiveTime: true, timeout: timeout)
    }

    /// First frame whose content time (`contentNs`) is after `afterNs`; the latest frame on timeout (callers compare
    /// `contentNs` to tell fresh from stale).
    func frame(displayedAfterNs afterNs: UInt64, timeout: TimeInterval) async -> CapturedFrame? {
        await frame(after: afterNs, byReceiveTime: false, timeout: timeout)
    }

    private func frame(after afterNs: UInt64, byReceiveTime: Bool, timeout: TimeInterval) async -> CapturedFrame? {
        if let latest = latestFrame, (byReceiveTime ? latest.receivedNs : latest.contentNs) > afterNs { return latest }
        let token = UUID()
        let fresh: CapturedFrame? = await withCheckedContinuation { continuation in
            lock.withLock { waiters.append(Waiter(token: token, afterNs: afterNs, byReceiveTime: byReceiveTime, continuation: continuation)) }
            sampleQueue.asyncAfter(deadline: .now() + max(0, timeout)) { [weak self] in
                self?.expireWaiter(token)
            }
        }
        return fresh ?? latestFrame
    }

    struct Settled {
        let frame: CapturedFrame?
        let settleMs: Double
        let settled: Bool
        let changed: Bool
        var changedFrames = 0
    }

    /// `post_action_push`: waits for the screen to react to the input posted at `afterInputNs` and go quiet
    /// (SettleTracker), never longer than `cap`. A screen that does not react returns after ~2 frame intervals.
    func settledFrame(afterInputNs: UInt64, cap: TimeInterval) async -> Settled {
        var tracker = SettleTracker(lastInputNs: afterInputNs, cap: cap, frameInterval: frameInterval)
        var lastSeen = afterInputNs
        for frame in lock.withLock({ ring }) where frame.contentNs > afterInputNs {
            tracker.observe(frameDisplayNs: frame.contentNs)
            lastSeen = max(lastSeen, frame.contentNs)
        }
        while true {
            let now = MachClock.nowNs()
            switch tracker.decision(nowNs: now) {
            case .push(let settled, let changed):
                return Settled(frame: latestFrame, settleMs: tracker.settleMs(atNs: now), settled: settled, changed: changed,
                               changedFrames: tracker.changedFrames)
            case .wait(let until):
                let timeout = Double(until &- now) / 1e9
                if let frame = await frame(displayedAfterNs: lastSeen, timeout: timeout), frame.contentNs > lastSeen {
                    tracker.observe(frameDisplayNs: frame.contentNs)
                    lastSeen = frame.contentNs
                }
            }
        }
    }

    /// Latest frame whose coverage contains `rect`, waiting up to `timeout` for one (after a sourceRect change).
    /// - Parameter exact: Require a frame whose coverage *is* `rect` (bench: proves a sourceRect frame arrived).
    func coveringFrame(_ rect: CGRect, timeout: TimeInterval, exact: Bool = false) async -> CapturedFrame? {
        let deadline = MachClock.nowNs() + UInt64(max(0, timeout) * 1e9)
        var after: UInt64 = 0
        while true {
            if let latest = latestFrame,
               exact ? latest.coveredRect == rect.integral : latest.coveredRect.insetBy(dx: -1, dy: -1).contains(rect) { return latest }
            let now = MachClock.nowNs()
            guard now < deadline else { return nil }
            after = max(after, latestFrame?.contentNs ?? 0)
            _ = await frame(displayedAfterNs: after, timeout: Double(deadline - now) / 1e9)
        }
    }

    /// Frame callbacks on the sample queue (keep them short; hop to your own queue for heavy work).
    func addFrameListener(_ body: @escaping (CapturedFrame) -> Void) -> UUID {
        let id = UUID()
        lock.withLock { listeners[id] = body }
        return id
    }

    func removeFrameListener(_ id: UUID) {
        _ = lock.withLock { listeners.removeValue(forKey: id) }
    }

    /// Fraction of the screen (0..1) that differs between the last frame at/before `date` and the newest frame.
    /// Returns 0 when no frame arrived after `date` (SCStream only delivers frames on change).
    func changedFraction(since date: Date) -> Double? {
        lock.withLock {
            guard let latest = thumbnailHistory.last else { return nil }
            guard latest.at > date else { return 0 }
            guard let reference = thumbnailHistory.last(where: { $0.at <= date }) else { return nil }
            return reference.thumbnail.changedFraction(to: latest.thumbnail)
        }
    }

    private func expireWaiter(_ token: UUID) {
        let expired: Waiter? = lock.withLock {
            guard let index = waiters.firstIndex(where: { $0.token == token }) else { return nil }
            return waiters.remove(at: index)
        }
        expired?.continuation.resume(returning: nil)
    }

    private func resumeWaiters(with frame: CapturedFrame?) {
        let ready: [CheckedContinuation<CapturedFrame?, Never>] = lock.withLock {
            guard let frame else {
                let all = waiters.map(\.continuation)
                waiters.removeAll()
                return all
            }
            let matched = waiters.filter { ($0.byReceiveTime ? frame.receivedNs : frame.contentNs) > $0.afterNs }
            let tokens = Set(matched.map(\.token))
            waiters.removeAll { tokens.contains($0.token) }
            return matched.map(\.continuation)
        }
        ready.forEach { $0.resume(returning: frame) }
    }
}

extension ScreenCaptureEngine: SCStreamOutput {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let statusRaw = info[.status] as? Int,
              SCFrameStatus(rawValue: statusRaw) == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer else { return }
        let receivedNs = MachClock.nowNs()
        let displayTicks = (info[.displayTime] as? UInt64) ?? (info[.displayTime] as? NSNumber)?.uint64Value ?? 0
        let displayNs = displayTicks > 0 ? MachClock.ns(fromTicks: displayTicks) : receivedNs

        let width = CVPixelBufferGetWidth(pixelBuffer), height = CVPixelBufferGetHeight(pixelBuffer)
        // Which coverage produced this buffer: frames displayed before the last sourceRect update belong to the old one.
        let covered: CGRect? = lock.withLock {
            let preferred = displayNs >= coverageAppliedNs ? coverage : previousCoverage
            let other = displayNs >= coverageAppliedNs ? previousCoverage : coverage
            for candidate in [preferred, other] where Int(candidate.width) == width && Int(candidate.height) == height {
                return candidate
            }
            return nil
        }
        guard let covered else {
            // Transitional buffer of unknown geometry: never hand it out (logged so a sourceRect mismatch is visible).
            let (count, cov) = lock.withLock { () -> (Int, CGRect) in droppedGeometry += 1; return (droppedGeometry, coverage) }
            if count <= 5 || count % 100 == 0 {
                Flight.rec("capture", "buffer.unknown_geometry", ["buffer": .array([.of(width), .of(height)]), "coverage": Flight.rect(cov),
                                                                  "dropped": .of(count)])
            }
            return
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        let thumbnail: LuminanceThumbnail? = {
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
            return LuminanceThumbnail.fromBGRA(base: base, width: width, height: height,
                                               bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer))
        }()
        CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)
        guard let thumbnail else { return }

        let now = Date()
        let (frame, changed, listeners): (CapturedFrame, Bool, [(CapturedFrame) -> Void]) = lock.withLock {
            seq += 1
            let frame = CapturedFrame(pixelBuffer: pixelBuffer, capturedAt: now, receivedNs: receivedNs, displayNs: displayNs,
                                      coveredRect: covered, thumbnail: thumbnail, seq: seq)
            ring.append(frame)
            if ring.count > 2 { ring.removeFirst(ring.count - 2) }
            thumbnailHistory.append((now, thumbnail))
            if thumbnailHistory.count > 64 { thumbnailHistory.removeFirst(thumbnailHistory.count - 64) }
            let changed = diffGate.evaluate(thumbnail)
            if changed { lastChangeAt = now }
            return (frame, changed, listenerSnapshot)
        }
        resumeWaiters(with: frame)
        listeners.forEach { $0(frame) }
        if changed { onVisualChange?(now) }
    }
}

extension ScreenCaptureEngine: SCStreamDelegate {
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log.error("capture stopped: \(error.localizedDescription, privacy: .public)")
        lock.withLock {
            if self.stream === stream { self.stream = nil }
        }
        resumeWaiters(with: nil)
    }
}
