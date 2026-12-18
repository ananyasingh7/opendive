// ABOUTME: Production frame pipeline shared by AppModel and `--v11-integration`: coverage, settle, AX ∥ windows ∥ vImage,
// ABOUTME: redaction, JPEG, v1.1 frame_meta (timing/ids/roi), plus action execution with `post_action_push`.

import AppKit
import Foundation
import OpenDiveCore
import os

/// One frame to send: daemon request (v1 / v1.1 `request_id`, `include_ax`, `roi`), diff, pushed post-action
/// (`post_action_push`) or reactive verification.
struct FrameRequest: @unchecked Sendable {
    var trigger: FrameTrigger
    var maxEdge: Int?
    var quality: Int?
    var includeAx = true
    var observationId: String?
    var roi: NormalizedROI?
    var basisFrameId: String?
    var batchId: String?
    var settle: (ms: Double, settled: Bool)?
    /// Frame already chosen by the settle tracker.
    var preferredFrame: CapturedFrame?

    init(trigger: FrameTrigger, maxEdge: Int?, quality: Int?) {
        self.trigger = trigger
        self.maxEdge = maxEdge
        self.quality = quality
    }
}

/// Everything `FramePipeline.produce` needs, resolved on the main actor by the caller.
struct FrameJob: @unchecked Sendable {
    let request: FrameRequest
    let display: DisplayInfo
    let viewport: CGRect
    let captureRegion: CGRect
    let mapper: CoordinateMapper
    let imageMapper: CoordinateMapper
    let coverageTarget: CGRect?
    let edge: Int
    let quality: Int
    let blocklist: SensitiveAppBlocklist
    let maskSecure: Bool
    let legacySettle: TimeInterval
    let lastInputNs: UInt64
    let restartedNs: UInt64
    let frameRequestId: String
}

enum FramePipeline {
    private static let log = Logger(subsystem: "com.opendive.app", category: "frames")

    /// Builds and sends one frame. `onGeometry` runs (for non-ROI frames) right before the bytes leave, so any action
    /// referring to this frame is mapped with its geometry.
    static func produce(_ job: FrameJob, capture: ScreenCaptureEngine, ax: AXSnapshotter, client: DaemonClient,
                        onFrontmost: @Sendable (FrontmostAppInfo?) -> Void = { _ in },
                        onSent: @Sendable (SentFrame) -> Void = { _ in },
                        onGeometry: @Sendable (CGSize) async -> Void) async {
        let request = job.request, trigger = job.request.trigger, display = job.display, viewport = job.viewport
        let captureRegion = job.captureRegion, imageMapper = job.imageMapper, coverageTarget = job.coverageTarget
        let edge = job.edge, q = job.quality, blocklist = job.blocklist, maskSecure = job.maskSecure
        let legacySettle = job.legacySettle, lastInputNs = job.lastInputNs, restartedNs = job.restartedNs
        let frameRequestId = job.frameRequestId
        let requestedNs = MachClock.nowNs()
        let coverageChanged = capture.currentCoverage != (coverageTarget ?? display.quartzBounds)
        if coverageChanged { await capture.setCoverage(coverageTarget) }

        var frame = request.preferredFrame
        var settle = request.settle
        if let f = frame, !f.coveredRect.insetBy(dx: -1, dy: -1).contains(captureRegion) { frame = nil }
        if frame == nil, trigger == .postAction, settle == nil, lastInputNs > 0, requestedNs &- lastInputNs < 3_000_000_000 {
            // v1 daemon request after its own sleep: settle on our input time instead of a blind timeout.
            let settled = await capture.settledFrame(afterInputNs: max(lastInputNs, restartedNs), cap: legacySettle)
            frame = settled.frame
            settle = (settled.settleMs, settled.settled)
        }
        if frame == nil || !(frame!.coveredRect.insetBy(dx: -1, dy: -1).contains(captureRegion)) {
            frame = await capture.coveringFrame(captureRegion, timeout: coverageChanged ? 0.25 : 1.0)
        }
        if frame == nil, coverageTarget != nil {
            // Fallback: whole display (sourceRect could not be applied or produced no frame).
            await capture.setCoverage(nil)
            frame = await capture.coveringFrame(captureRegion, timeout: 0.3)
        }
        let waitedMs = MachClock.ms(from: requestedNs, to: MachClock.nowNs())
        guard let frame else {
            log.error("no frame available for \(trigger.rawValue, privacy: .public)")
            Flight.rec("capture", "frame.dropped", ["request": .string(frameRequestId), "reason": "no_frame",
                                                    "trigger": .string(trigger.rawValue), "waited_ms": .of(waitedMs)])
            return
        }

        // AX ∥ window inventory ∥ crop+scale; redaction is painted before the single JPEG encode.
        let includeAx = request.includeAx
        async let axTask: (AXSnapshot, Double) = Task.detached(priority: .high) {
            let t0 = MachClock.nowNs()
            if includeAx {
                let snap = ax.snapshot(display: imageMapper, blocklist: blocklist)
                return (snap, MachClock.ms(from: t0, to: MachClock.nowNs()))
            }
            // include_ax false: secure fields must still be masked; reuse a fresh snapshot's rects when possible.
            let app = NSWorkspace.shared.frontmostApplication
            let info = app.map { FrontmostAppInfo(name: $0.localizedName ?? "Unknown", bundleId: $0.bundleIdentifier, windowTitle: nil) }
            if !maskSecure || ax.recentSecureRects(maxAge: 1.0) != nil {
                let rects = maskSecure ? (ax.recentSecureRects(maxAge: 1.0) ?? []) : []
                return (AXSnapshot(frontmost: info, elements: [], secureFieldRects: rects, withheld: false, elapsedMs: 0),
                        MachClock.ms(from: t0, to: MachClock.nowNs()))
            }
            var snap = ax.snapshot(display: imageMapper, blocklist: blocklist, retainHandles: true)
            snap.elements = []
            return (snap, MachClock.ms(from: t0, to: MachClock.nowNs()))
        }.value
        async let windowsTask: [WindowSnapshot] = Task.detached(priority: .high) { WindowInventory.onScreenWindows() }.value
        let prepareStart = MachClock.nowNs()
        let prepared = FrameComposer.prepare(frame: frame, region: captureRegion, maxEdge: edge)
        let prepareMs = MachClock.ms(from: prepareStart, to: MachClock.nowNs())
        let (snapshot, axMs) = await axTask
        let windows = await windowsTask
        let finishStart = MachClock.nowNs()
        guard let prepared,
              case let regions = RedactionPlanner.plan(displayBounds: prepared.region, imageSize: prepared.size, windows: windows,
                                                       secureFieldRects: snapshot.secureFieldRects, blocklist: blocklist,
                                                       maskSecureFields: maskSecure),
              let encoded = FrameComposer.finish(prepared, regions: regions, quality: q) else {
            log.error("frame compose failed")
            Flight.rec("capture", "frame.dropped", ["request": .string(frameRequestId), "reason": "compose_failed"])
            return
        }
        let composeMs = prepareMs + MachClock.ms(from: finishStart, to: MachClock.nowNs())
        let timing = FrameTiming(capturedAtMs: MachClock.ms(frame.contentNs),
                                 frameAgeMs: MachClock.ms(from: frame.contentNs, to: MachClock.nowNs()),
                                 composeMs: composeMs, axMs: axMs, bytes: encoded.data.count)
        let meta = FrameMetaPayload(
            frameId: UUID().uuidString.lowercased(), mimeType: encoded.mimeType, displayId: display.id,
            width: Int(encoded.pixelSize.width), height: Int(encoded.pixelSize.height), trigger: trigger,
            frontmostApp: snapshot.frontmost, axElements: includeAx ? snapshot.elements : [],
            redactedRegions: regions.map(\.contractInfo), batchId: request.batchId, observationId: request.observationId,
            roi: request.roi?.array, basisFrameId: request.basisFrameId, settleMs: settle.map { ($0.ms * 10).rounded() / 10 },
            settled: settle?.settled, timing: timing)
        // Record the geometry before the frame leaves, so any action referring to it is mapped with it. ROI crops
        // never replace it: their coordinates are mapped back to the viewport by the daemon.
        if request.roi == nil { await onGeometry(encoded.pixelSize) }
        // The app the model is about to see: what the pre-click occlusion guard protects.
        onFrontmost(snapshot.frontmost)
        client.sendScreenFrame(imageBytes: encoded.data, meta: meta)
        if request.roi == nil {
            // v1.3 introspection reads exactly this (redacted) frame later: a reference, not a copy.
            let w = max(encoded.pixelSize.width, 1), h = max(encoded.pixelSize.height, 1)
            let redacted = regions.map { r -> [Int] in
                [Int(r.pixelRect.minX * 1000 / w), Int(r.pixelRect.minY * 1000 / h),
                 Int((r.pixelRect.maxX * 1000 / w).rounded(.up)), Int((r.pixelRect.maxY * 1000 / h).rounded(.up))]
            }
            onSent(SentFrame(jpeg: encoded.data, pixelSize: encoded.pixelSize, mapper: job.mapper, frontmost: snapshot.frontmost,
                             redacted: redacted))
        }
        Flight.rec("capture", "frame.sent", [
            "request": .string(frameRequestId), "frame_id": .string(meta.frameId), "trigger": .string(trigger.rawValue),
            "display_id": .of(display.id), "region": Flight.rect(viewport), "capture_region": Flight.rect(captureRegion),
            "covered": Flight.rect(frame.coveredRect), "source_pixels": Flight.size(frame.pixelSize),
            "size": Flight.size(encoded.pixelSize), "mime": .string(encoded.mimeType), "bytes": .of(encoded.data.count),
            "quality": .of(q), "max_edge": .of(edge), "wait_ms": .of(waitedMs), "prepare_ms": .of(prepareMs),
            "compose_ms": .of(composeMs), "ax_ms": .of(axMs), "frame_age_ms": .of(timing.frameAgeMs),
            "ax_elements": .of(meta.axElements.count), "include_ax": .bool(includeAx), "batch_id": .of(request.batchId),
            "observation_id": .of(request.observationId), "settle_ms": .of(settle?.ms), "settled": .of(settle?.settled),
            "frontmost": .of(snapshot.frontmost?.name), "window_title": .of(snapshot.frontmost?.windowTitle),
            "redactions": .array(regions.map { ["reason": .string($0.reason), "pixel_rect": Flight.rect($0.pixelRect)] }),
        ])
        log.info("frame sent \(trigger.rawValue, privacy: .public) \(Int(encoded.pixelSize.width))x\(Int(encoded.pixelSize.height)) ax=\(meta.axElements.count) compose=\(composeMs, format: .fixed(precision: 1))ms")
    }

    /// Runs a batch; sends `action.result` the moment the last input lands, then (v1.1 `post_action_push`) the settled
    /// post-action frame through `dispatch`.
    static func executeAndPush(
        _ payload: ActionExecutePayload, mode: SessionMode, mapper: CoordinateMapper, hooks: ExecutorHooks,
        executor: ActionExecutor, capture: ScreenCaptureEngine, client: DaemonClient,
        followDisplay: @Sendable () async -> Bool, dispatch: @Sendable (FrameRequest) async -> Void
    ) async {
        let batchStartNs = MachClock.nowNs()
        let result = await executor.execute(payload, mode: mode, mapper: mapper, hooks: hooks)
        // `last_input_at`: the batch's last posted event; a batch that posted none (e.g. only `wait`) settles from its end.
        let lastInputNs = executor.lastInputNs >= batchStartNs ? executor.lastInputNs : MachClock.nowNs()
        var displayMoved = false
        if result.status == .ok, payload.actions.contains(where: { $0.tool == .focusApp }) {
            // The app may have come up on another monitor: move capture there *before* the result, so the
            // display-only config_update precedes the daemon's post_action frame request.
            displayMoved = await followDisplay()
        }
        log.notice("""
            action.result batch=\(result.batchId ?? "-", privacy: .public) status=\(result.status.rawValue, privacy: .public) \
            completed=\(result.completedCount, privacy: .public)/\(payload.actions.count, privacy: .public) \
            elapsed=\(result.elapsedMs, privacy: .public)ms error=\(result.error ?? "null", privacy: .public)
            """)
        let plan = PostActionPush.plan(status: result.status, captureAfter: payload.captureAfter)
        client.send(MessageType.actionResult, result) // plan[0] is always .sendResult
        guard plan.count > 1, let after = payload.captureAfter else { return }
        var request = FrameRequest(trigger: .postAction, maxEdge: after.maxEdge, quality: after.quality)
        request.includeAx = after.includeAx ?? true
        request.observationId = after.observationId
        request.batchId = payload.batchId
        if displayMoved {
            // Capture is restarting on another display: the settle evidence of the old stream does not apply.
            request.settle = (ms: 0, settled: false)
        } else {
            let settled = await capture.settledFrame(afterInputNs: lastInputNs, cap: after.settleCap)
            request.settle = (ms: settled.settleMs, settled: settled.settled)
            request.preferredFrame = settled.frame
        }
        await dispatch(request)
    }
}
