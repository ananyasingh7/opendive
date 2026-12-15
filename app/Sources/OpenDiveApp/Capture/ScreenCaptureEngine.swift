// ABOUTME: Continuous ScreenCaptureKit display stream (SPEC §4.1) excluding every OpenDive.app window.
// ABOUTME: Keeps a 2-frame RAM ring buffer and runs the 64×36 perceptual diff gate on each new frame.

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
    let thumbnail: LuminanceThumbnail
}

final class ScreenCaptureEngine: NSObject, @unchecked Sendable {
    private let log = Logger(subsystem: "com.opendive.app", category: "capture")
    private let sampleQueue = DispatchQueue(label: "com.opendive.capture.samples", qos: .userInteractive)
    private let lock = NSLock()

    private var stream: SCStream?
    private var ring: [CapturedFrame] = [] // newest last, max 2
    private var diffGate = PerceptualDiffGate()
    /// Recent luminance thumbnails (~2.3 KB each) for "how much changed since T" queries.
    private var thumbnailHistory: [(at: Date, thumbnail: LuminanceThumbnail)] = []
    private var lastChangeAt = Date.distantPast
    private struct Waiter {
        let token: UUID
        let after: Date
        let continuation: CheckedContinuation<CapturedFrame?, Never>
    }

    private var waiters: [Waiter] = []
    private(set) var displayID: CGDirectDisplayID?

    /// Called on the sample queue whenever the diff gate reports a meaningful change.
    var onVisualChange: ((Date) -> Void)?

    var isRunning: Bool { lock.withLock { stream != nil } }

    var lastVisualChange: Date { lock.withLock { lastChangeAt } }

    var latestFrame: CapturedFrame? { lock.withLock { ring.last } }

    // MARK: Lifecycle

    func start(displayID: CGDirectDisplayID) async throws {
        await stop()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw NSError(domain: "OpenDive.Capture", code: 1, userInfo: [NSLocalizedDescriptionKey: "Display \(displayID) not available"])
        }
        // Exclude OpenDive itself so overlays, pill, drawer and HUDs never reach the model.
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownBundle = Bundle.main.bundleIdentifier
        let excluded = content.applications.filter { $0.processID == ownPID || ($0.bundleIdentifier == ownBundle && ownBundle != nil) }
        let filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])

        let config = SCStreamConfiguration()
        // Capture at logical resolution: frames are downscaled to ≤1440 px anyway, so Retina pixels are wasted work.
        config.width = display.width
        config.height = display.height
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.queueDepth = 4
        config.showsCursor = true
        config.capturesAudio = false

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        try await stream.startCapture()
        lock.withLock {
            self.stream = stream
            self.displayID = displayID
            self.ring.removeAll()
            self.thumbnailHistory.removeAll()
            self.diffGate.reset()
        }
        log.info("capture started display=\(displayID) \(display.width)x\(display.height)")
    }

    func stop() async {
        let current: SCStream? = lock.withLock {
            let s = stream
            stream = nil
            ring.removeAll()
            return s
        }
        if let current {
            try? await current.stopCapture()
        }
        resumeWaiters(with: nil)
    }

    /// Returns the first frame captured after `date`, or the latest frame after `timeout`.
    /// SCStream delivers no frames while the screen is static, so a timeout is the normal "unchanged" path.
    func frame(capturedAfter date: Date, timeout: TimeInterval) async -> CapturedFrame? {
        if let latest = latestFrame, latest.capturedAt > date { return latest }
        let token = UUID()
        let fresh: CapturedFrame? = await withCheckedContinuation { continuation in
            lock.withLock { waiters.append(Waiter(token: token, after: date, continuation: continuation)) }
            sampleQueue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.expireWaiter(token)
            }
        }
        return fresh ?? latestFrame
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
            let matched = waiters.filter { frame.capturedAt > $0.after }.map(\.continuation)
            waiters.removeAll { frame.capturedAt > $0.after }
            return matched
        }
        ready.forEach { $0.resume(returning: frame) }
    }
}

extension ScreenCaptureEngine: SCStreamOutput {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: statusRaw) == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer else { return }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        let thumbnail: LuminanceThumbnail? = {
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
            return LuminanceThumbnail.fromBGRA(base: base,
                                               width: CVPixelBufferGetWidth(pixelBuffer),
                                               height: CVPixelBufferGetHeight(pixelBuffer),
                                               bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer))
        }()
        CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)
        guard let thumbnail else { return }

        let now = Date()
        let frame = CapturedFrame(pixelBuffer: pixelBuffer, capturedAt: now, thumbnail: thumbnail)
        let changed: Bool = lock.withLock {
            ring.append(frame)
            if ring.count > 2 { ring.removeFirst(ring.count - 2) }
            thumbnailHistory.append((now, thumbnail))
            if thumbnailHistory.count > 64 { thumbnailHistory.removeFirst(thumbnailHistory.count - 64) }
            let changed = diffGate.evaluate(thumbnail)
            if changed { lastChangeAt = now }
            return changed
        }
        resumeWaiters(with: frame)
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
