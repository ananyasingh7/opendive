// ABOUTME: Bounded native reflex loop (IPC v1.1 §6.3) on the hot 60 fps SCStream: colour/diff/template/text/AX
// ABOUTME: detectors, stale-frame rejection, zero-glide clicks, hard caps, and instant abort on takeover/Esc×2/window change.

import AppKit
import CoreVideo
import Foundation
import OpenDiveCore
import Vision
import os

final class ReactiveTargetEngine: @unchecked Sendable {
    struct Context {
        let start: ReactiveStartPayload
        let limits: ReactiveLimits
        /// Viewport the daemon's 0..1000 refers to (Quartz global).
        let viewport: CGRect
        let displayID: CGDirectDisplayID
        let blocklist: SensitiveAppBlocklist
        let maskSecureFields: Bool
        /// Secure-field rects known at start (latest AX snapshot).
        let secureRects: [CGRect]
        /// Protocol/detector verification only (`--v11-integration`): detections count as actions but no CGEvent is
        /// ever posted. Never set by AppModel.
        var dryRun = false
    }

    var onEvent: ((ReactiveEventPayload) -> Void)?
    /// Called once per run, on the engine queue.
    var onEnded: ((ReactiveEndedPayload) -> Void)?
    /// Synthetic pointer positions (takeover detector must not see our own jumps as the user's).
    var onSyntheticCursor: ((CGPoint) -> Void)?

    private let log = Logger(subsystem: "com.opendive.app", category: "reactive")
    private let queue = DispatchQueue(label: "com.opendive.reactive", qos: .userInteractive)
    private let lock = NSLock()
    private let capture: ScreenCaptureEngine
    private let executor: ActionExecutor
    private let ax: AXSnapshotter

    // Guarded by `lock` (read from any thread).
    private var activeId: String?
    private var pendingAbort: (reason: ReactiveEndReason, error: String?)?
    private var busy = false

    // Engine-queue state.
    private var context: Context?
    private var run: ReactiveRun?
    private var stale = StaleFrameFilter()
    private var stability = StabilityGate(required: 1)
    private var listener: UUID?
    private var ticker: DispatchSourceTimer?
    private var frontPid: pid_t?
    private var roiGlobal: CGRect = .zero
    private var diffReference: LumaGrid?
    /// diff_centroid: the reference that detected the target we last clicked. A later change that only returns the
    /// screen to it (the clicked target fading out) is absorbed into the baseline instead of being clicked.
    private var diffPreAction: LumaGrid?
    private var template: TemplateMatcher?
    /// Reused across template_match frames (engine queue only): no per-frame grid / candidate allocations.
    private let detectorScratch = DetectorScratch()
    private var lastTextScanNs: UInt64 = 0
    /// text_match: newest frame Vision actually read. A frame that arrived inside the 15 Hz throttle is scanned from
    /// tick() once the throttle allows; SCStream sends nothing more for a static screen (live arena: ~1 s reactions).
    private var textScannedSeq: UInt64 = 0
    private var lastRedactionCheckNs: UInt64 = 0
    private var lastAXPollNs: UInt64 = 0
    private var firstSeenNs: UInt64?
    /// Last frame examined and whether it was re-examined after the stale window (static-screen re-check).
    private var lastFrameSeq: UInt64 = 0
    private var recheckedSeq: UInt64 = 0

    init(capture: ScreenCaptureEngine, executor: ActionExecutor, ax: AXSnapshotter) {
        self.capture = capture
        self.executor = executor
        self.ax = ax
    }

    var isActive: Bool { lock.withLock { activeId != nil } }
    var currentId: String? { lock.withLock { activeId } }

    // MARK: Control (any thread)

    /// Starts a run (ending any previous one as `cancelled`). Returns the immediate end payload if rejected.
    func start(_ context: Context) {
        if isActive { abort(.cancelled, error: "superseded by \(context.start.reactiveId)") }
        lock.withLock {
            activeId = context.start.reactiveId
            pendingAbort = nil
        }
        queue.async { self.begin(context) }
    }

    /// Ends the current run at the next frame/tick (within one event). Safe from the event-tap thread.
    func abort(_ reason: ReactiveEndReason, error: String? = nil) {
        let shouldFinish: Bool = lock.withLock {
            guard activeId != nil, pendingAbort == nil else { return false }
            pendingAbort = (reason, error)
            return true
        }
        if shouldFinish { queue.async { self.finish(reason, error: error) } }
    }

    func cancel(reactiveId: String?) {
        guard reactiveId == nil || reactiveId == currentId else { return }
        abort(.cancelled)
    }

    private var abortRequested: Bool { lock.withLock { pendingAbort != nil } }

    // MARK: Run (engine queue)

    private func begin(_ ctx: Context) {
        context = ctx
        let now = MachClock.nowNs()
        run = ReactiveRun(reactiveId: ctx.start.reactiveId, limits: ctx.limits, startedNs: now)
        stale = StaleFrameFilter(frameInterval: capture.frameInterval)
        stability = StabilityGate(required: ctx.limits.stableFrames)
        frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        roiGlobal = ctx.limits.roi.globalRect(in: ctx.viewport)
        diffReference = nil
        diffPreAction = nil
        // Only frames delivered after start are examined (as before): the dropped-frame catch-up in tick() must not
        // act on what was already on screen (template_match would click its own basis).
        lastFrameSeq = capture.latestFrame?.seq ?? 0
        textScannedSeq = lastFrameSeq
        lastTextScanNs = 0
        template = nil
        firstSeenNs = nil
        Flight.rec("reactive", "start", payload: ctx.start, extra: ["viewport": Flight.rect(ctx.viewport), "roi_global": Flight.rect(roiGlobal)])

        if let reason = redactionConflict() {
            finish(reason, error: "roi intersects a redacted region")
            return
        }
        if let frame = capture.latestFrame {
            prepareModeState(with: frame)
        }
        if ctx.start.mode == .templateMatch, template == nil {
            finish(.error, error: "template_roi could not be captured from the current frame")
            return
        }
        if ctx.start.mode == .axAppear { startAXObserver() }
        if ctx.start.mode == .textMatch { Self.visionWarmup }
        listener = capture.addFrameListener { [weak self] frame in self?.offer(frame) }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.02, repeating: 0.02, leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        ticker = timer
        log.notice("reactive \(ctx.start.reactiveId, privacy: .public) started mode=\(ctx.start.mode.rawValue, privacy: .public)")
    }

    /// Latest-frame-wins hand-off from the sample queue.
    private func offer(_ frame: CapturedFrame) {
        let accept: Bool = lock.withLock {
            guard activeId != nil, pendingAbort == nil, !busy else { return false }
            busy = true
            return true
        }
        guard accept else { return }
        queue.async {
            defer { self.lock.withLock { self.busy = false } }
            self.process(frame)
        }
    }

    private func tick() {
        guard let run, let ctx = context, !abortRequested else { return }
        let now = MachClock.nowNs()
        if let reason = run.stopReason(nowNs: now) {
            finish(reason)
            return
        }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != frontPid {
            finish(.windowChanged, error: "frontmost app changed")
            return
        }
        if capture.displayID != ctx.displayID {
            finish(.windowChanged, error: "display changed")
            return
        }
        if now &- lastRedactionCheckNs > 250_000_000 {
            lastRedactionCheckNs = now
            if let reason = redactionConflict() {
                finish(reason, error: "roi intersects a redacted region")
                return
            }
        }
        // ax_appear: AXObserver notifications trigger an immediate check; this 50 ms poll is the fallback for apps
        // that post no notifications.
        if ctx.start.mode == .axAppear, now &- lastAXPollNs > 50_000_000 { axCheck(now: now) }
        if let latest = capture.latestFrame {
            if latest.seq > lastFrameSeq {
                // offer() is latest-frame-wins and drops frames that arrive while a detection runs; if the screen then
                // goes static, nothing newer comes and the target would wait for an unrelated repaint (live
                // text_match: ~1 s reactions behind a 12 ms Vision scan). Examine the newest frame here.
                process(latest)
            } else if ctx.start.mode == .textMatch, latest.seq > textScannedSeq, now &- lastTextScanNs >= Self.textScanIntervalNs {
                process(latest) // processed inside the 15 Hz throttle but never read by Vision: read it now
            }
        }
        // Static screen after our action: SCStream sends nothing new, so re-examine the last frame once the stale
        // window has passed (a target that is still there is real).
        if ctx.start.mode != .axAppear, let recheck = stale.recheckAtNs, now >= recheck,
           let latest = capture.latestFrame, latest.seq == lastFrameSeq, recheckedSeq != latest.seq {
            recheckedSeq = latest.seq
            process(latest, evidenceNs: now)
        }
        emitEventIfDue()
    }

    private func axCheck(now: UInt64) {
        guard let ctx = context, run != nil, !abortRequested else { return }
        lastAXPollNs = now
        let signature = ctx.start.signature ?? ReactiveSignature()
        guard let found = ax.findElement(role: signature.axRole, label: signature.axLabel, in: roiGlobal) else {
            _ = stability.observe(nil)
            return
        }
        let point = CGPoint(x: found.midX, y: found.midY)
        run?.noteSeen(nowNs: now)
        if stale.isStale(evidenceNs: now, detection: point) {
            run?.noteStale()
        } else if stability.observe(point) {
            act(at: point, seenNs: axNotifiedNs ?? now)
        }
        axNotifiedNs = nil
    }

    // MARK: AX notifications (ax_appear)

    private var axObserver: AXObserver?
    /// When the last AX notification arrived (reaction is measured from it).
    private var axNotifiedNs: UInt64?

    private func startAXObserver() {
        guard let pid = frontPid else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            var observer: AXObserver?
            let callback: AXObserverCallback = { _, _, _, refcon in
                guard let refcon else { return }
                let engine = Unmanaged<ReactiveTargetEngine>.fromOpaque(refcon).takeUnretainedValue()
                let at = MachClock.nowNs()
                engine.queue.async {
                    if engine.axNotifiedNs == nil { engine.axNotifiedNs = at }
                    engine.axCheck(now: at)
                }
            }
            guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return }
            let app = AXUIElementCreateApplication(pid)
            let refcon = Unmanaged.passUnretained(self).toOpaque()
            for name in [kAXCreatedNotification, kAXWindowCreatedNotification, kAXLayoutChangedNotification,
                         kAXFocusedUIElementChangedNotification, kAXValueChangedNotification, kAXTitleChangedNotification] {
                AXObserverAddNotification(observer, app, name as CFString, refcon)
            }
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            self.queue.async { self.axObserver = observer }
        }
    }

    private func stopAXObserver() {
        guard let observer = axObserver else { return }
        axObserver = nil
        DispatchQueue.main.async {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
    }

    /// Vision's first request costs ~50–200 ms (model load; Phase 3 offline bench): pay it before the first target.
    private static let visionWarmup: Void = {
        let ctx = CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                            bitmapInfo: CGImageAlphaInfo.none.rawValue)
        if let image = ctx?.makeImage() {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .fast
            try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        }
    }()

    /// Vision text scans run at most at 15 Hz.
    static let textScanIntervalNs: UInt64 = 66_000_000

    private func process(_ frame: CapturedFrame, evidenceNs: UInt64? = nil) {
        guard let ctx = context, run != nil, !abortRequested else { return }
        lastFrameSeq = max(lastFrameSeq, frame.seq)
        guard frame.coveredRect.insetBy(dx: -1, dy: -1).contains(roiGlobal) else {
            finish(.windowChanged, error: "capture coverage no longer contains the roi")
            return
        }
        guard let detection = detect(in: frame, ctx: ctx) else {
            _ = stability.observe(nil)
            if firstSeenNs != nil, stability.required > 1 { firstSeenNs = nil }
            return
        }
        if stale.isStale(evidenceNs: max(frame.contentNs, evidenceNs ?? 0), detection: detection) {
            run?.noteStale()
            return
        }
        run?.noteSeen(nowNs: MachClock.nowNs())
        if firstSeenNs == nil { firstSeenNs = frame.contentNs }
        guard stability.observe(detection) else { return }
        act(at: detection, seenNs: firstSeenNs ?? frame.contentNs)
    }

    private func act(at detection: CGPoint, seenNs: UInt64) {
        guard let ctx = context, var run, !abortRequested else { return }
        let now = MachClock.nowNs()
        guard run.canAct(nowNs: now) else { return }
        let target = CGPoint(x: detection.x + CGFloat(ctx.start.action.offsetX ?? 0), y: detection.y + CGFloat(ctx.start.action.offsetY ?? 0))
        do {
            let posted: UInt64
            switch ctx.start.action.tool {
            case _ where ctx.dryRun:
                posted = MachClock.nowNs()
            case .keyPress:
                posted = try executor.reflexKey(KeyMap.chord(ctx.start.action.keys ?? []))
            default:
                onSyntheticCursor?(target)
                posted = try executor.reflexClick(at: target, button: ctx.start.action.button ?? "left")
            }
            let reaction = MachClock.ms(from: seenNs, to: posted)
            run.noteAction(atNs: posted, reactionMs: reaction > 0 ? reaction : nil)
            stale.noteAction(atNs: posted, point: ctx.start.action.tool == .keyPress ? nil : detection)
        } catch ActionExecutor.ExecutorError.protectedUI(let bundle) {
            self.run = run
            finish(.error, error: "system authentication dialog frontmost (\(bundle)); reflex stopped")
            return
        } catch {
            run.noteMiss()
            log.error("reactive action failed: \(String(describing: error), privacy: .public)")
        }
        self.run = run
        firstSeenNs = nil
        stability.reset()
        if ctx.start.mode == .diffCentroid { // re-baseline after our own change; keep what we clicked against
            diffPreAction = diffReference
            diffReference = nil
        }
        if let reason = run.stopReason(nowNs: MachClock.nowNs()) {
            finish(reason)
            return
        }
        emitEventIfDue()
    }

    private func emitEventIfDue() {
        guard var run else { return }
        if let event = run.eventIfDue(nowNs: MachClock.nowNs()) { onEvent?(event) }
        self.run = run
    }

    private func finish(_ reason: ReactiveEndReason, error: String? = nil) {
        guard let run else {
            lock.withLock { activeId = nil; pendingAbort = nil }
            return
        }
        if let listener { capture.removeFrameListener(listener) }
        stopAXObserver()
        axNotifiedNs = nil
        listener = nil
        ticker?.cancel()
        ticker = nil
        let ended = run.ended(reason: reason, nowNs: MachClock.nowNs(), error: error)
        self.run = nil
        context = nil
        lock.withLock {
            activeId = nil
            pendingAbort = nil
        }
        log.notice("reactive \(ended.reactiveId, privacy: .public) ended reason=\(reason.rawValue, privacy: .public) actions=\(ended.actions, privacy: .public)")
        Flight.rec("reactive", "ended", payload: ended)
        onEnded?(ended)
    }

    // MARK: Detection

    private func pixelRect(_ global: CGRect, in frame: CapturedFrame) -> CGRect {
        CaptureViewport.pixelCrop(region: global, display: frame.coveredRect, pixelSize: frame.pixelSize)
    }

    private func globalPoint(_ p: CGPoint, in frame: CapturedFrame) -> CGPoint {
        let size = frame.pixelSize
        return CGPoint(x: frame.coveredRect.minX + p.x * frame.coveredRect.width / size.width,
                       y: frame.coveredRect.minY + p.y * frame.coveredRect.height / size.height)
    }

    private func withView<T>(_ frame: CapturedFrame, _ body: (BGRAView) -> T?) -> T? {
        let buffer = frame.pixelBuffer
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        return body(BGRAView(base: base, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
                             bytesPerRow: CVPixelBufferGetBytesPerRow(buffer)))
    }

    private func prepareModeState(with frame: CapturedFrame) {
        guard let ctx = context else { return }
        let signature = ctx.start.signature ?? ReactiveSignature()
        switch ctx.start.mode {
        case .templateMatch:
            guard let roi = NormalizedROI(signature.templateRoi), frame.coveredRect.contains(roi.globalRect(in: ctx.viewport)) else { return }
            let rect = pixelRect(roi.globalRect(in: ctx.viewport), in: frame)
            template = withView(frame) { TemplateMatcher($0, rect: rect) }
        case .diffCentroid:
            let rect = pixelRect(roiGlobal, in: frame)
            diffReference = withView(frame) { LumaGrid($0, roi: rect, stride: 3) }
        default:
            break
        }
    }

    private func detect(in frame: CapturedFrame, ctx: Context) -> CGPoint? {
        let signature = ctx.start.signature ?? ReactiveSignature()
        let roi = pixelRect(roiGlobal, in: frame)
        let minArea = signature.minAreaPx ?? 16
        let maxArea = signature.maxAreaPx ?? Int.max
        let found: CGPoint?
        switch ctx.start.mode {
        case .colorBlob:
            found = withView(frame) {
                ColorBlobDetector.detect($0, roi: roi, rgb: signature.rgb ?? [], tolerance: signature.tolerance ?? 32,
                                         minArea: minArea, maxArea: maxArea)?.point
            }
        case .diffCentroid:
            guard let reference = diffReference else {
                // First frame after (re)start or after our own action: becomes the new baseline.
                if stale.reflectsLastAction(frameDisplayNs: frame.contentNs) {
                    diffReference = withView(frame) { LumaGrid($0, roi: roi, stride: 3) }
                }
                return nil
            }
            let threshold = signature.diffThreshold ?? 28
            let preAction = diffPreAction
            let (point, reverted): (CGPoint?, Bool) = withView(frame) { view in
                guard let hit = DiffCentroidDetector.detect(view, reference: reference, threshold: threshold,
                                                            minArea: minArea, maxArea: maxArea) else { return (nil, false) }
                if let preAction, DiffCentroidDetector.reverts(view, to: preAction, within: hit.bounds, threshold: threshold) {
                    return (nil, true)
                }
                return (hit.point, false)
            } ?? (nil, false)
            if reverted {
                // The clicked target went away: new baseline, nothing to click.
                diffReference = withView(frame) { LumaGrid($0, roi: roi, stride: 3) }
                Flight.rec("reactive", "diff.reverted", ["frame_seq": .of(Int(frame.seq))])
                return nil
            }
            found = point
        case .templateMatch:
            guard let template else { return nil }
            found = withView(frame) { template.detect($0, roi: roi, maxMeanDiff: signature.tolerance ?? 24, scratch: detectorScratch)?.point }
        case .textMatch:
            let now = MachClock.nowNs()
            guard now &- lastTextScanNs >= Self.textScanIntervalNs, let text = signature.text else { return nil } // ≤15 Hz Vision
            lastTextScanNs = now
            textScannedSeq = max(textScannedSeq, frame.seq)
            found = recognize(text: text, in: frame, roi: roi)
            let scanMs = Double(MachClock.nowNs() &- now) / 1e6
            if scanMs > 150 { // Vision stall (live arena saw a rare ~1 s reaction); keep the evidence
                Flight.rec("reactive", "text.scan_slow", ["ms": .of(scanMs), "found": .bool(found != nil),
                                                         "roi": .array([.of(Double(roi.width)), .of(Double(roi.height))])])
            }
        case .axAppear:
            return nil // polled in tick()
        }
        return found.map { globalPoint($0, in: frame) }
    }

    /// Vision fast text recognition on the ROI crop; centre of the first observation containing `text`.
    private func recognize(text: String, in frame: CapturedFrame, roi: CGRect) -> CGPoint? {
        guard let bitmap = withView(frame, { VImageComposer.scale($0, crop: roi, to: roi.integral.size) }),
              let image = bitmap.cgImage() else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US"]
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do { try withExtendedLifetime(bitmap) { try handler.perform([request]) } } catch { return nil }
        let wanted = text.lowercased()
        for observation in request.results ?? [] {
            guard let candidate = observation.topCandidates(1).first, candidate.string.lowercased().contains(wanted) else { continue }
            var box = observation.boundingBox
            if let range = candidate.string.lowercased().range(of: wanted),
               let sub = try? candidate.boundingBox(for: range) { box = sub.boundingBox }
            // Vision boxes are normalized, bottom-left origin.
            return CGPoint(x: roi.minX + box.midX * roi.width, y: roi.minY + (1 - box.midY) * roi.height)
        }
        return nil
    }

    // MARK: Safety

    /// `.redacted` when a blocklisted window or (when masking) a secure field intersects the ROI.
    private func redactionConflict() -> ReactiveEndReason? {
        guard let ctx = context else { return nil }
        let windows = WindowInventory.onScreenWindows()
        if windows.contains(where: { ctx.blocklist.isBlocked(ownerName: $0.ownerName, bundleId: $0.bundleId) && $0.bounds.intersects(roiGlobal) }) {
            return .redacted
        }
        if ctx.maskSecureFields {
            let secure = ax.recentSecureRects(maxAge: 2) ?? ctx.secureRects
            if secure.contains(where: { $0.intersects(roiGlobal) }) { return .redacted }
        }
        return nil
    }
}
