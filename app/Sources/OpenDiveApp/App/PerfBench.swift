// ABOUTME: `--perf-bench <report.json>`: live baseline of capture, resize/encode, AX, actions, post-action frame detection,
// ABOUTME: loopback IPC, flight-recorder cost and a target-click reaction arena. Writes JSON + a table; clicks only its own window.

import Accelerate
import AppKit
import ApplicationServices
import CoreAudio
import CoreImage
import CoreMedia
import CoreVideo
import ImageIO
import Network
import OpenDiveCore
import ScreenCaptureKit
import UniformTypeIdentifiers
import os

@inline(__always) func perfNowNs() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
@inline(__always) func perfMs(_ start: UInt64, _ end: UInt64) -> Double { Double(end &- start) / 1_000_000 }

@MainActor
enum PerfBench {
    struct Request {
        let reportPath: String
        /// Empty = all sections. `--perf-only capture,encode,ax,pipeline,actions,detect,ipc,recorder,audio,arena`.
        let only: Set<String>
        let iterations: Int
    }

    static func request(from args: [String] = CommandLine.arguments) -> Request? {
        guard let flag = args.firstIndex(of: "--perf-bench"), flag + 1 < args.count else { return nil }
        var only: Set<String> = []
        if let i = args.firstIndex(of: "--perf-only"), i + 1 < args.count {
            only = Set(args[i + 1].split(separator: ",").map { String($0).lowercased() })
        }
        var iterations = 100
        if let i = args.firstIndex(of: "--perf-iterations"), i + 1 < args.count, let n = Int(args[i + 1]) { iterations = max(5, n) }
        return Request(reportPath: args[flag + 1], only: only, iterations: iterations)
    }

    private static let log = Logger(subsystem: "com.opendive.app", category: "perfbench")

    // MARK: Scoreboard

    private final class Board {
        var rows: [PerfRow] = []
        var facts: [String: JSONValue] = [:]
        var notes: [String] = []
        func add(_ section: String, _ metric: String, _ samples: [Double], unit: String = "ms", note: String = "") {
            rows.append(PerfRow(section: section, metric: metric, stats: PerfStats(samples), unit: unit, note: note))
        }
    }

    static func run(_ request: Request) async -> Bool {
        let board = Board()
        func wants(_ section: String) -> Bool { request.only.isEmpty || request.only.contains(section) }
        let n = request.iterations
        let startedAt = Date()
        // Same as a normal run (logging defaults on); `open --env OPENDIVE_LOG_DIR=<dir>` keeps bench lines out of the real logs.
        FlightRecorder.app.isEnabled = true
        defer { FlightRecorder.app.flush() }
        let previousApp = NSWorkspace.shared.frontmostApplication
        let savedCursor = CGEvent(source: nil)?.location ?? .zero
        defer {
            CGWarpMouseCursorPosition(savedCursor)
            previousApp?.activate()
        }

        // Environment.
        let displays = DisplayCatalog.all()
        board.facts["env"] = [
            "os": .string(ProcessInfo.processInfo.operatingSystemVersionString),
            "cpu_count": .of(ProcessInfo.processInfo.activeProcessorCount),
            "memory_gb": .of(Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824),
            "ax_trusted": .bool(AXIsProcessTrusted()),
            "screen_recording": .bool(CGPreflightScreenCaptureAccess()),
            "imageio_webp_encode": .bool(FrameComposer.supportsWebP),
            "displays": .array(displays.map { ["id": .of($0.id), "name": .string($0.name), "bounds": Flight.rect($0.quartzBounds),
                                               "scale": .of(Double($0.scale))] }),
            "frontmost_at_start": .of(previousApp?.localizedName),
        ]
        guard AXIsProcessTrusted(), CGPreflightScreenCaptureAccess() else {
            board.notes.append("ABORTED: needs Accessibility + Screen Recording for this OpenDive build")
            write(board, request: request, startedAt: startedAt)
            return false
        }
        // Pre-flight: never start (or continue) while a system authentication dialog is frontmost. The gate latches and
        // is also checked by every bench loop (BenchWindow.userInterrupted) and every DirectClicker click.
        let gate = LiveInputGate.harness
        gate.reset()
        func gateAborted(_ step: String) -> Bool {
            guard !gate.clear(step) else { return false }
            board.notes.append(gate.abortReason ?? "ABORTED")
            write(board, request: request, startedAt: startedAt)
            return true
        }
        if gateAborted("pre-flight") { return false }

        // Work display = where the frontmost window is (what production would capture), and its anchored viewport.
        let front = DisplayCatalog.frontmostWindow()
        let workDisplay = front.flatMap { f in DisplayCatalog.displayID(containing: f.bounds, in: displays) }
            .flatMap { id in displays.first { $0.id == id } } ?? DisplayCatalog.defaultDisplay() ?? displays[0]
        let region = CaptureViewport.region(display: workDisplay.quartzBounds, anchor: front?.bounds, attached: front?.attached ?? [],
                                            previous: nil, framing: .tight)
        board.facts["work"] = ["display_id": .of(workDisplay.id), "display_bounds": Flight.rect(workDisplay.quartzBounds),
                               "frontmost": .of(front?.owner), "window": Flight.rect(front?.bounds), "region": Flight.rect(region)]

        let production = ScreenCaptureEngine()
        var sample: CapturedFrame?
        if wants("capture") || wants("encode") || wants("pipeline") {
            sample = await captureSection(board, engine: production, display: workDisplay, n: n)
        }
        if wants("encode"), let sample {
            encodeSection(board, frame: sample, region: region, display: workDisplay, n: n)
        }
        if wants("ax") {
            await axSection(board, region: region, display: workDisplay, n: n)
        }
        if wants("pipeline"), let sample {
            await pipelineSection(board, frame: sample, region: region, display: workDisplay, n: max(20, n / 2))
        }
        await production.stop()
        if gateAborted("ipc/recorder/audio sections") { return false }
        if wants("ipc") { await ipcSection(board, n: n) }
        if wants("recorder") { recorderSection(board) }
        if wants("audio") { audioSection(board) }

        // Sections that need the bench window on the primary display.
        if wants("actions") || wants("detect") || wants("arena") {
            if gateAborted("bench window sections") { return false }
            let bench = BenchWindow()
            defer { bench.close() }
            if wants("actions") { await actionsSection(board, bench: bench, n: n) }
            if wants("detect") || wants("arena") {
                let engine = ScreenCaptureEngine()
                if wants("detect") { await detectSection(board, bench: bench, engine: engine, n: n) }
                if wants("arena") { await arenaSection(board, bench: bench, engine: engine) }
                await engine.stop()
            }
        }
        if let reason = gate.abortReason {
            board.notes.append(reason)
            write(board, request: request, startedAt: startedAt)
            return false
        }
        write(board, request: request, startedAt: startedAt)
        return true
    }

    private static func write(_ board: Board, request: Request, startedAt: Date) {
        let table = PerfTable.render(board.rows) + (board.notes.isEmpty ? "" : "\n\nnotes:\n" + board.notes.map { "- \($0)" }.joined(separator: "\n"))
        var root = board.facts
        root["rows"] = .array(board.rows.map(\.json))
        root["notes"] = .of(board.notes)
        root["started_at"] = .string(ISO8601DateFormatter().string(from: startedAt))
        root["duration_s"] = .of(Date().timeIntervalSince(startedAt))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(JSONValue.object(root)) {
            try? data.write(to: URL(fileURLWithPath: request.reportPath))
        }
        let tablePath = (request.reportPath as NSString).deletingPathExtension + ".txt"
        try? (table + "\n").write(toFile: tablePath, atomically: true, encoding: .utf8)
        print(table)
        log.notice("perf bench written to \(request.reportPath, privacy: .public)")
    }

    // MARK: Capture

    private static func captureSection(_ board: Board, engine: ScreenCaptureEngine, display: DisplayInfo, n: Int) async -> CapturedFrame? {
        var starts: [Double] = []
        var firstFrames: [Double] = []
        for _ in 0..<3 {
            let t0 = perfNowNs()
            do { try await engine.start(displayID: display.id) } catch {
                board.notes.append("capture start failed: \(error.localizedDescription)")
                return nil
            }
            starts.append(perfMs(t0, perfNowNs()))
            _ = await engine.frame(capturedAfter: .distantPast, timeout: 1.0)
            firstFrames.append(perfMs(t0, perfNowNs()))
            await engine.stop()
        }
        board.add("capture", "stream_start (SCStream.startCapture)", starts)
        board.add("capture", "stream_start_to_first_frame", firstFrames)
        try? await engine.start(displayID: display.id)
        guard let frame = await engine.frame(capturedAfter: .distantPast, timeout: 1.0) else {
            board.notes.append("no frame from production stream")
            return nil
        }
        let width = CVPixelBufferGetWidth(frame.pixelBuffer), height = CVPixelBufferGetHeight(frame.pixelBuffer)
        board.facts["stream"] = ["pixel_width": .of(width), "pixel_height": .of(height), "fps_cap": .of(engine.fps),
                                 "pixel_format": "BGRA", "bytes_per_frame": .of(CVPixelBufferGetDataSize(frame.pixelBuffer))]

        var grabs: [Double] = []
        for _ in 0..<1000 {
            let t0 = perfNowNs()
            _ = engine.latestFrame
            grabs.append(perfMs(t0, perfNowNs()))
        }
        board.add("capture", "hot_ring_grab (latestFrame)", grabs, note: "\(width)x\(height) BGRA ring, 0 copies")

        var thumbs: [Double] = []
        for _ in 0..<n {
            let t0 = perfNowNs()
            CVPixelBufferLockBaseAddress(frame.pixelBuffer, .readOnly)
            if let base = CVPixelBufferGetBaseAddress(frame.pixelBuffer) {
                _ = LuminanceThumbnail.fromBGRA(base: base, width: width, height: height,
                                                bytesPerRow: CVPixelBufferGetBytesPerRow(frame.pixelBuffer))
            }
            CVPixelBufferUnlockBaseAddress(frame.pixelBuffer, .readOnly)
            thumbs.append(perfMs(t0, perfNowNs()))
        }
        board.add("capture", "diff_thumbnail_64x36 (per stream frame)", thumbs, note: "runs on every delivered frame")

        // sourceRect coverage: time until a frame of the new geometry arrives on a static screen, and its size.
        if let front = DisplayCatalog.frontmostWindow(), display.quartzBounds.width > 2600 {
            let region = CaptureViewport.region(display: display.quartzBounds, anchor: front.bounds, attached: front.attached, previous: nil,
                                                framing: .tight)
            var applies: [Double] = []
            var covered: CapturedFrame?
            for i in 0..<6 {
                let target: CGRect? = i % 2 == 0 ? region : nil
                let t0 = perfNowNs()
                await engine.setCoverage(target)
                covered = await engine.coveringFrame(target ?? display.quartzBounds, timeout: 1.0, exact: true)
                if covered?.coveredRect == (target ?? display.quartzBounds).integral { applies.append(perfMs(t0, perfNowNs())) }
            }
            await engine.setCoverage(region)
            if let f = await engine.coveringFrame(region, timeout: 1.0, exact: true) {
                board.facts["stream_viewport"] = ["pixel_width": .of(Int(f.pixelSize.width)), "pixel_height": .of(Int(f.pixelSize.height)),
                                                  "bytes_per_frame": .of(CVPixelBufferGetDataSize(f.pixelBuffer))]
                board.add("capture", "sourceRect_update→covering_frame", applies,
                          note: "\(applies.count)/6 applied; viewport buffer \(Int(f.pixelSize.width))x\(Int(f.pixelSize.height)) = \(String(format: "%.1f", Double(CVPixelBufferGetDataSize(f.pixelBuffer)) / 1_048_576)) MB")
            } else {
                board.notes.append("sourceRect: no covering frame arrived on a static screen")
            }
            _ = covered
            await engine.setCoverage(nil)
            _ = await engine.coveringFrame(display.quartzBounds, timeout: 1.0)
        }

        // One-shot SCScreenshotManager (what a non-streaming design would pay per request).
        if let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
           let scDisplay = content.displays.first(where: { $0.displayID == display.id }) {
            let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
            let config = SCStreamConfiguration()
            config.width = scDisplay.width
            config.height = scDisplay.height
            config.pixelFormat = kCVPixelFormatType_32BGRA
            var shots: [Double] = []
            for _ in 0..<min(20, n) {
                let t0 = perfNowNs()
                _ = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config)
                shots.append(perfMs(t0, perfNowNs()))
            }
            board.add("capture", "one_shot SCScreenshotManager", shots, note: "for comparison only (not used)")
        }
        return frame
    }

    // MARK: Encode

    private struct Variant { let edge: Int; let label: String }
    private static let edges: [Variant] = [
        Variant(edge: 1440, label: "1440x810"), Variant(edge: 1024, label: "1024x576"),
        Variant(edge: 896, label: "896x504"), Variant(edge: 768, label: "768x432"),
    ]

    private static func encodeSection(_ board: Board, frame: CapturedFrame, region: CGRect, display: DisplayInfo, n: Int) {
        var matrix: [JSONValue] = []
        let codecs: [FrameCodec] = FrameComposer.supportsWebP ? [.jpeg, .webp] : [.jpeg]
        for codec in codecs {
            for variant in edges {
                for quality in [80, 65, 55] {
                    var times: [Double] = []
                    var bytes = 0
                    var size = CGSize.zero
                    let iterations = codec == .jpeg ? n : max(10, n / 3)
                    for _ in 0..<iterations {
                        let t0 = perfNowNs()
                        let out = FrameComposer.composeLegacy(pixelBuffer: frame.pixelBuffer, region: region, display: display.quartzBounds,
                                                              maxEdge: variant.edge, quality: quality, codec: codec, planRegions: { _ in [] })
                        times.append(perfMs(t0, perfNowNs()))
                        bytes = out?.0.data.count ?? 0
                        size = out?.0.pixelSize ?? .zero
                    }
                    let metric = "legacy_\(codec.rawValue)_\(variant.edge)_q\(quality)"
                    board.add("encode", metric, times, note: "\(Int(size.width))x\(Int(size.height)) \(kb(bytes))")
                    matrix.append(["path": "legacy", "codec": .string(codec.rawValue), "max_edge": .of(variant.edge),
                                   "quality": .of(quality), "width": .of(Int(size.width)), "height": .of(Int(size.height)),
                                   "bytes": .of(bytes), "stats": PerfStats(times).json])
                }
            }
        }

        // Production (Phase 2): vImage prepare + redaction-free finish (JPEG), and ROI crops.
        for variant in edges {
            for quality in [80, 65, 55] {
                var times: [Double] = [], bytes = 0, size = CGSize.zero
                for _ in 0..<n {
                    let t0 = perfNowNs()
                    guard let prepared = FrameComposer.prepare(frame: frame, region: region, maxEdge: variant.edge),
                          let out = FrameComposer.finish(prepared, regions: [], quality: quality) else { break }
                    times.append(perfMs(t0, perfNowNs()))
                    bytes = out.data.count
                    size = out.pixelSize
                }
                board.add("encode.vimage", "vimage_jpeg_\(variant.edge)_q\(quality)", times, note: "\(Int(size.width))x\(Int(size.height)) \(kb(bytes))")
                matrix.append(["path": "vimage", "codec": "jpeg", "max_edge": .of(variant.edge), "quality": .of(quality),
                               "width": .of(Int(size.width)), "height": .of(Int(size.height)), "bytes": .of(bytes), "stats": PerfStats(times).json])
            }
        }
        // Phase 3: VideoToolbox JPEG vs ImageIO on the production vImage path (VT is used only for q63–67).
        for (edgeValue, quality) in [(1024, 65), (896, 60), (768, 65)] {
            for hardware in [false, true] {
                FrameComposer.useHardwareJPEG = hardware
                var times: [Double] = [], bytes = 0
                let poolBefore = BufferPool.shared.stats
                for _ in 0..<n {
                    let t0 = perfNowNs()
                    guard let prepared = FrameComposer.prepare(frame: frame, region: region, maxEdge: edgeValue) else { break }
                    let data = hardware ? HardwareJPEGEncoder.shared.encode(prepared.bitmap, quality: quality) : prepared.bitmap.jpeg(quality: quality)
                    times.append(perfMs(t0, perfNowNs()))
                    bytes = data?.count ?? 0
                }
                let pool = BufferPool.shared.stats
                let stats = PerfStats(times)
                // Live pooled path: p99 + BufferPool hits/misses for exactly these n frames (Phase 4 pool on real frames).
                board.add("encode.jpeg_engine", "\(hardware ? "videotoolbox" : "imageio")_\(edgeValue)_q\(quality) (scale+encode)", times,
                          note: String(format: "%@; p99 %.3f ms; pool hits %d misses %d retained %.1f MB", kb(bytes), stats.p99,
                                       pool.hits - poolBefore.hits, pool.misses - poolBefore.misses, Double(pool.retainedBytes) / 1_048_576))
            }
        }
        FrameComposer.useHardwareJPEG = true

        // Redaction cost (two secure-field blocks with labels) on the production path.
        var redacted: [Double] = []
        let fakeRegions = [RedactionRegion(reason: "secure_field", pixelRect: CGRect(x: 100, y: 100, width: 300, height: 40), normalizedBounds: [0, 0, 1, 1]),
                           RedactionRegion(reason: "sensitive_app:1Password", pixelRect: CGRect(x: 400, y: 200, width: 400, height: 300), normalizedBounds: [0, 0, 1, 1])]
        for _ in 0..<n {
            let t0 = perfNowNs()
            guard let prepared = FrameComposer.prepare(frame: frame, region: region, maxEdge: 1024),
                  FrameComposer.finish(prepared, regions: fakeRegions, quality: 65) != nil else { break }
            redacted.append(perfMs(t0, perfNowNs()))
        }
        board.add("encode.vimage", "vimage_jpeg_1024_q65 + 2 redactions", redacted)
        for (label, values, edgeValue) in [("center_half", [250, 250, 750, 750], 1024), ("top_left_quarter_zoom", [0, 0, 500, 500], 1024),
                                           ("small_button_zoom", [400, 400, 520, 480], 768)] {
            guard let roi = NormalizedROI(values) else { continue }
            let rect = roi.globalRect(in: region)
            var times: [Double] = [], bytes = 0, size = CGSize.zero
            for _ in 0..<n {
                let t0 = perfNowNs()
                guard let prepared = FrameComposer.prepare(frame: frame, region: rect, maxEdge: edgeValue),
                      let out = FrameComposer.finish(prepared, regions: [], quality: 65) else { break }
                times.append(perfMs(t0, perfNowNs()))
                bytes = out.data.count
                size = out.pixelSize
            }
            let crop = CaptureViewport.pixelCrop(region: rect, display: frame.coveredRect, pixelSize: frame.pixelSize)
            let zoom = size.width / max(1, crop.width)
            board.add("encode.roi", "roi_\(label)_\(edgeValue)_q65", times,
                      note: "\(Int(crop.width))x\(Int(crop.height)) src → \(Int(size.width))x\(Int(size.height)) (\(String(format: "%.2f", zoom))x) \(kb(bytes))")
        }

        // Stage breakdown of the legacy path (1024, q65, JPEG).
        let source = CIImage(cvPixelBuffer: frame.pixelBuffer)
        let crop = CaptureViewport.pixelCrop(region: region, display: display.quartzBounds, pixelSize: source.extent.size)
        let ciCrop = CaptureViewport.bottomLeftCrop(crop, pixelHeight: source.extent.height)
        var cropT: [Double] = [], drawT: [Double] = [], encT: [Double] = []
        let target = FrameComposer.targetSize(source: crop.size, maxEdge: 1024)
        for _ in 0..<n {
            let t0 = perfNowNs()
            guard let cg = FrameComposer.ciContext.createCGImage(source, from: ciCrop) else { break }
            let t1 = perfNowNs()
            guard let ctx = CGContext(data: nil, width: Int(target.width), height: Int(target.height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { break }
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(origin: .zero, size: target))
            guard let scaled = ctx.makeImage() else { break }
            let t2 = perfNowNs()
            _ = FrameComposer.encode(scaled, quality: 65, codec: .jpeg)
            let t3 = perfNowNs()
            cropT.append(perfMs(t0, t1)); drawT.append(perfMs(t1, t2)); encT.append(perfMs(t2, t3))
        }
        board.add("encode.stages", "1_ci_crop_to_cgimage", cropT, note: "\(Int(crop.width))x\(Int(crop.height)) src")
        board.add("encode.stages", "2_cgcontext_high_resize", drawT, note: "→ \(Int(target.width))x\(Int(target.height))")
        board.add("encode.stages", "3_imageio_jpeg_q65", encT)

        // Candidate A: one GPU pass (CI crop + Lanczos scale + CIContext JPEG).
        // Candidate B: vImage scale straight from the locked pixel buffer + ImageIO JPEG (no CI round trip).
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        for variant in edges {
            let size = FrameComposer.targetSize(source: crop.size, maxEdge: variant.edge)
            var gpu: [Double] = [], gpuBytes = 0
            for _ in 0..<max(20, n / 2) {
                let t0 = perfNowNs()
                let scale = size.width / crop.width
                let image = source.cropped(to: ciCrop)
                    .transformed(by: CGAffineTransform(translationX: -ciCrop.minX, y: -ciCrop.minY))
                    .applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1.0])
                let data = FrameComposer.ciContext.jpegRepresentation(
                    of: image, colorSpace: srgb,
                    options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.65])
                gpu.append(perfMs(t0, perfNowNs()))
                gpuBytes = data?.count ?? 0
            }
            board.add("encode.candidates", "ci_gpu_lanczos_jpeg_\(variant.edge)_q65", gpu, note: kb(gpuBytes))

            var vimg: [Double] = [], vBytes = 0, vScale: [Double] = []
            let dstW = Int(size.width), dstH = Int(size.height)
            let dstRow = dstW * 4
            let dst = UnsafeMutableRawPointer.allocate(byteCount: dstRow * dstH, alignment: 64)
            defer { dst.deallocate() }
            for _ in 0..<max(20, n / 2) {
                let t0 = perfNowNs()
                CVPixelBufferLockBaseAddress(frame.pixelBuffer, .readOnly)
                guard let base = CVPixelBufferGetBaseAddress(frame.pixelBuffer) else {
                    CVPixelBufferUnlockBaseAddress(frame.pixelBuffer, .readOnly)
                    break
                }
                let bpr = CVPixelBufferGetBytesPerRow(frame.pixelBuffer)
                var src = vImage_Buffer(data: base + Int(crop.minY) * bpr + Int(crop.minX) * 4, height: vImagePixelCount(crop.height),
                                        width: vImagePixelCount(crop.width), rowBytes: bpr)
                var out = vImage_Buffer(data: dst, height: vImagePixelCount(dstH), width: vImagePixelCount(dstW), rowBytes: dstRow)
                vImageScale_ARGB8888(&src, &out, nil, vImage_Flags(kvImageNoFlags))
                CVPixelBufferUnlockBaseAddress(frame.pixelBuffer, .readOnly)
                let t1 = perfNowNs()
                let ctx = CGContext(data: dst, width: dstW, height: dstH, bitsPerComponent: 8, bytesPerRow: dstRow, space: srgb,
                                    bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
                if let image = ctx?.makeImage() {
                    vBytes = FrameComposer.encode(image, quality: 65, codec: .jpeg)?.data.count ?? 0
                }
                vimg.append(perfMs(t0, perfNowNs()))
                vScale.append(perfMs(t0, t1))
            }
            board.add("encode.candidates", "vimage_scale_jpeg_\(variant.edge)_q65", vimg,
                      note: "\(kb(vBytes)); scale-only p50 \(String(format: "%.2f", PerfStats(vScale).p50)) ms")
        }
        board.facts["encode_matrix"] = .array(matrix)
    }

    // MARK: AX

    private static func axSection(_ board: Board, region: CGRect, display: DisplayInfo, n: Int) async {
        let ax = AXSnapshotter()
        let blocklist = SensitiveAppBlocklist()
        /// Production recomputes the viewport per frame around the frontmost window; do the same per measured app.
        func currentMapper() -> CoordinateMapper {
            let displays = DisplayCatalog.all()
            guard let front = DisplayCatalog.frontmostWindow(),
                  let id = DisplayCatalog.displayID(containing: front.bounds, in: displays),
                  let d = displays.first(where: { $0.id == id }) else {
                return CoordinateMapper(displayBounds: region, surfaceBounds: display.quartzBounds)
            }
            let r = CaptureViewport.region(display: d.quartzBounds, anchor: front.bounds, attached: front.attached, previous: nil,
                                                framing: .tight)
            return CoordinateMapper(displayBounds: r, surfaceBounds: d.quartzBounds)
        }
        func measure(_ label: String, iterations: Int) {
            let mapper = currentMapper()
            let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
            var times: [Double] = []
            var counts: [Double] = []
            var last = AXSnapshot(frontmost: nil, elements: [], secureFieldRects: [], withheld: false, elapsedMs: 0)
            for _ in 0..<iterations {
                let t0 = perfNowNs()
                last = ax.snapshot(display: mapper, blocklist: blocklist)
                times.append(perfMs(t0, perfNowNs()))
                counts.append(Double(last.elements.count))
            }
            board.add("ax", "snapshot_\(label)", times, note: "\(app): \(Int(PerfStats(counts).p50)) elements (budget 45 ms)")
            if let meta = try? EnvelopeCodec.encode(type: MessageType.perceptionFrameMeta, payload: FrameMetaPayload(
                frameId: UUID().uuidString.lowercased(), mimeType: "image/jpeg", displayId: display.id, width: 1280, height: 720,
                trigger: .postAction, frontmostApp: last.frontmost, axElements: last.elements, redactedRegions: [])) {
                var encodes: [Double] = []
                for _ in 0..<iterations {
                    let t0 = perfNowNs()
                    _ = try? EnvelopeCodec.encode(type: MessageType.perceptionFrameMeta, payload: FrameMetaPayload(
                        frameId: "x", mimeType: "image/jpeg", displayId: display.id, width: 1280, height: 720, trigger: .postAction,
                        frontmostApp: last.frontmost, axElements: last.elements, redactedRegions: []))
                    encodes.append(perfMs(t0, perfNowNs()))
                }
                board.add("ax", "frame_meta_json_encode_\(label)", encodes, note: "\(kb(meta.utf8.count)) JSON for \(last.elements.count) elements")
            }
        }
        measure("frontmost", iterations: n)
        for bundle in ["com.apple.iCal", "com.apple.finder", "com.apple.MobileSMS", "com.apple.Safari"] {
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first else { continue }
            app.activate()
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundle else { continue }
            measure(app.localizedName ?? bundle, iterations: max(20, n / 2))
        }
        // Chromium / Electron: element counts without (before) and with (after) AXManualAccessibility.
        for bundle in ["com.google.Chrome", "com.openai.chat", "com.openai.codex", "com.google.antigravity", "com.spotify.client",
                       "com.tinyspeck.slackmacgap", "com.microsoft.VSCode", "company.thebrowser.Browser"] {
            guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first else { continue }
            app.activate()
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundle else { continue }
            let name = app.localizedName ?? bundle
            AXSnapshotter.chromiumEnablingDisabled = true
            let fresh = AXSnapshotter()
            let before = fresh.snapshot(display: currentMapper(), blocklist: blocklist)
            AXSnapshotter.chromiumEnablingDisabled = false
            _ = fresh.snapshot(display: currentMapper(), blocklist: blocklist) // enables, tree builds asynchronously
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            var after = fresh.snapshot(display: currentMapper(), blocklist: blocklist)
            var times: [Double] = []
            for _ in 0..<max(10, n / 5) {
                let t0 = perfNowNs()
                after = fresh.snapshot(display: currentMapper(), blocklist: blocklist)
                times.append(perfMs(t0, perfNowNs()))
            }
            board.add("ax.chromium", "snapshot_\(name)", times,
                      note: "elements before \(before.elements.count) → after \(after.elements.count) (AXManualAccessibility)")
            board.facts["ax_chromium_\(bundle)"] = ["before": .of(before.elements.count), "after": .of(after.elements.count)]
        }

        var inventory: [Double] = [], frontWin: [Double] = [], owner: [Double] = []
        for _ in 0..<n {
            var t0 = perfNowNs()
            _ = WindowInventory.onScreenWindows()
            inventory.append(perfMs(t0, perfNowNs()))
            t0 = perfNowNs()
            _ = DisplayCatalog.frontmostWindow()
            frontWin.append(perfMs(t0, perfNowNs()))
            t0 = perfNowNs()
            _ = ActionExecutor.windowOwner(at: CGPoint(x: region.midX, y: region.midY))
            owner.append(perfMs(t0, perfNowNs()))
        }
        board.add("hotpath", "WindowInventory.onScreenWindows (per frame)", inventory)
        board.add("hotpath", "DisplayCatalog.frontmostWindow (per frame+batch)", frontWin)
        board.add("hotpath", "ActionExecutor.windowOwner (per pointer action)", owner)
    }

    // MARK: Pipeline

    private static func pipelineSection(_ board: Board, frame: CapturedFrame, region: CGRect, display: DisplayInfo, n: Int) async {
        let ax = AXSnapshotter()
        let blocklist = SensitiveAppBlocklist()
        let mapper = CoordinateMapper(displayBounds: region, surfaceBounds: display.quartzBounds)
        // Daemon profiles (harness.py PROFILES): normal 1280/q75, fastest 1024/q70; Phase 2 recommendation 896/q60.
        for (label, edge, quality) in [("normal_1280_q75", 1280, 75), ("fastest_1024_q70", 1024, 70), ("proposed_896_q60", 896, 60)] {
            var legacy: [Double] = [], production: [Double] = [], legacyBytes = 0, productionBytes = 0
            for _ in 0..<n {
                let t0 = perfNowNs()
                _ = DisplayCatalog.frontmostWindow()
                let snapshot = ax.snapshot(display: mapper, blocklist: blocklist)
                let windows = WindowInventory.onScreenWindows()
                let out = FrameComposer.composeLegacy(pixelBuffer: frame.pixelBuffer, region: region, display: display.quartzBounds,
                                                      maxEdge: edge, quality: quality, codec: .jpeg, planRegions: { size in
                    RedactionPlanner.plan(displayBounds: region, imageSize: size, windows: windows,
                                          secureFieldRects: snapshot.secureFieldRects, blocklist: blocklist, maskSecureFields: true)
                })
                _ = try? EnvelopeCodec.encode(type: MessageType.perceptionFrameMeta, payload: FrameMetaPayload(
                    frameId: "x", mimeType: "image/jpeg", displayId: display.id, width: 1, height: 1, trigger: .postAction,
                    frontmostApp: snapshot.frontmost, axElements: snapshot.elements, redactedRegions: []))
                legacy.append(perfMs(t0, perfNowNs()))
                legacyBytes = out?.0.data.count ?? 0
            }
            for _ in 0..<n {
                // Mirrors AppModel.dispatchFrame: frontmostWindow, then AX ∥ windows ∥ vImage prepare, then paint + encode.
                let t0 = perfNowNs()
                _ = DisplayCatalog.frontmostWindow()
                async let axTask: AXSnapshot = Task.detached(priority: .high) { ax.snapshot(display: mapper, blocklist: blocklist) }.value
                async let windowsTask: [WindowSnapshot] = Task.detached(priority: .high) { WindowInventory.onScreenWindows() }.value
                let prepared = FrameComposer.prepare(frame: frame, region: region, maxEdge: edge)
                let snapshot = await axTask
                let windows = await windowsTask
                guard let prepared else { break }
                let regions = RedactionPlanner.plan(displayBounds: region, imageSize: prepared.size, windows: windows,
                                                    secureFieldRects: snapshot.secureFieldRects, blocklist: blocklist, maskSecureFields: true)
                let out = FrameComposer.finish(prepared, regions: regions, quality: quality)
                _ = try? EnvelopeCodec.encode(type: MessageType.perceptionFrameMeta, payload: FrameMetaPayload(
                    frameId: "x", mimeType: "image/jpeg", displayId: display.id, width: 1, height: 1, trigger: .postAction,
                    frontmostApp: snapshot.frontmost, axElements: snapshot.elements, redactedRegions: []))
                production.append(perfMs(t0, perfNowNs()))
                productionBytes = out?.data.count ?? 0
            }
            board.add("pipeline", "legacy_sequential_\(label)", legacy, note: "Phase 1 path, \(kb(legacyBytes))")
            board.add("pipeline", "production_parallel_vimage_\(label)", production, note: "AX ∥ windows ∥ vImage, \(kb(productionBytes))")
        }
    }

    // MARK: IPC loopback

    private static func ipcSection(_ board: Board, n: Int) async {
        guard let server = try? LoopbackWebSocket() else {
            board.notes.append("loopback websocket server failed to start")
            return
        }
        defer { server.stop() }
        guard let port = await server.ready() else {
            board.notes.append("loopback websocket server not ready")
            return
        }
        let session = URLSession(configuration: .ephemeral)
        let task = session.webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)")!)
        task.maximumMessageSize = 16 << 20
        task.resume()
        defer { task.cancel(with: .goingAway, reason: nil) }
        for (label, size) in [("tiny_text_rtt", 0), ("binary_45KB_rtt", 45_000), ("binary_120KB_rtt", 120_000), ("binary_300KB_rtt", 300_000)] {
            var times: [Double] = []
            let payload = Data(repeating: 0xAB, count: max(size, 1))
            for _ in 0..<n {
                let t0 = perfNowNs()
                do {
                    if size == 0 { try await task.send(.string("{\"type\":\"ping\"}")) } else { try await task.send(.data(payload)) }
                    _ = try await task.receive()
                } catch {
                    board.notes.append("websocket \(label) failed: \(error.localizedDescription)")
                    break
                }
                times.append(perfMs(t0, perfNowNs()))
            }
            board.add("ipc", "ws_loopback_\(label)", times, note: "URLSessionWebSocketTask → NWListener ack")
        }
    }

    // MARK: Flight recorder

    private static func recorderSection(_ board: Board) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("opendive-perfbench-\(getpid())")
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = FlightRecorder(rootDirectory: root, enabled: true)
        let action = ActionExecutePayload(batchId: "b", speed: .fastest, stopOnUiChange: false, actions: [
            ActionSpec(actionId: "a", tool: .mouseClick, args: ActionArgs(x: 500, y: 500)),
        ])
        var on: [Double] = []
        for i in 0..<5000 {
            let t0 = perfNowNs()
            recorder.record("bench", "event", payload: action, extra: ["i": .of(i)])
            on.append(perfMs(t0, perfNowNs()) * 1000)
        }
        let t0 = perfNowNs()
        recorder.flush()
        let drain = perfMs(t0, perfNowNs())
        recorder.isEnabled = false
        var off: [Double] = []
        for i in 0..<5000 {
            let t1 = perfNowNs()
            recorder.record("bench", "event", payload: action, extra: ["i": .of(i)])
            off.append(perfMs(t1, perfNowNs()) * 1000)
        }
        board.add("recorder", "record_call_enabled (caller cost)", on, unit: "us", note: "drain 5000 lines \(String(format: "%.1f", drain)) ms")
        board.add("recorder", "record_call_disabled", off, unit: "us")
    }

    // MARK: Audio (static device latency)

    private static func audioSection(_ board: Board) {
        func deviceLatency(input: Bool) -> [String: JSONValue] {
            var id = AudioObjectID(0)
            var size = UInt32(MemoryLayout<AudioObjectID>.size)
            var address = AudioObjectPropertyAddress(
                mSelector: input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr else { return [:] }
            let scope = input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput
            func u32(_ selector: AudioObjectPropertySelector) -> UInt32 {
                var value = UInt32(0), s = UInt32(MemoryLayout<UInt32>.size)
                var a = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
                return AudioObjectGetPropertyData(id, &a, 0, nil, &s, &value) == noErr ? value : 0
            }
            var rate = Float64(0), rs = UInt32(MemoryLayout<Float64>.size)
            var ra = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: scope,
                                                mElement: kAudioObjectPropertyElementMain)
            _ = AudioObjectGetPropertyData(id, &ra, 0, nil, &rs, &rate)
            let latency = u32(kAudioDevicePropertyLatency), safety = u32(kAudioDevicePropertySafetyOffset)
            let buffer = u32(kAudioDevicePropertyBufferFrameSize)
            let ms = rate > 0 ? Double(latency + safety + buffer) / rate * 1000 : 0
            board.add("audio", "\(input ? "input" : "output")_device_latency (static)", [ms],
                      note: "rate \(Int(rate)) Hz, latency \(latency)+safety \(safety)+buffer \(buffer) frames")
            return ["sample_rate": .of(rate), "latency_frames": .of(latency), "safety_frames": .of(safety), "buffer_frames": .of(buffer),
                    "total_ms": .of(ms)]
        }
        board.facts["audio"] = ["input": .object(deviceLatency(input: true)), "output": .object(deviceLatency(input: false)),
                                "mic_tap_buffer_ms": 32, "mic_chunk_ms": .of(Double(PCMCodec.micChunkSamples) / 16)]
    }

    // MARK: Actions

    private static func actionsSection(_ board: Board, bench: BenchWindow, n: Int) async {
        guard await bench.present() else {
            board.notes.append("bench window could not become key; actions skipped")
            return
        }
        let executor = ActionExecutor()
        let mapper = bench.display.mapper
        func payload(_ tool: ActionTool, _ args: ActionArgs, _ speed: SpeedMode) -> ActionExecutePayload {
            ActionExecutePayload(batchId: UUID().uuidString.lowercased(), speed: speed, stopOnUiChange: false,
                                 actions: [ActionSpec(actionId: UUID().uuidString.lowercased(), tool: tool, args: args)])
        }
        func randomPoint() -> CGPoint {
            let r = bench.canvasGlobalRect.insetBy(dx: 60, dy: 60)
            return CGPoint(x: .random(in: r.minX...r.maxX), y: .random(in: r.minY...r.maxY))
        }
        func norm(_ p: CGPoint) -> (Double, Double) {
            let b = mapper.displayBounds
            return (Double((p.x - b.minX) / b.width * 1000), Double((p.y - b.minY) / b.height * 1000))
        }
        for speed in [SpeedMode.normal, .fastest] {
            let iterations = speed == .normal ? max(10, n / 4) : max(20, n / 2)
            var moves: [Double] = [], clicksTotal: [Double] = [], clickArrive: [Double] = [], keys: [Double] = [], keyArrive: [Double] = []
            for _ in 0..<iterations {
                guard !bench.userInterrupted() else { break }
                let (x, y) = norm(randomPoint())
                let t0 = perfNowNs()
                _ = await executor.execute(payload(.mouseMove, ActionArgs(x: x, y: y), speed), mode: .act, mapper: mapper, hooks: ExecutorHooks())
                moves.append(perfMs(t0, perfNowNs()))
                bench.noteSyntheticCursor()
            }
            for _ in 0..<iterations {
                guard !bench.userInterrupted() else { break }
                let (x, y) = norm(randomPoint())
                bench.resetEvents()
                let t0 = perfNowNs()
                _ = await executor.execute(payload(.mouseClick, ActionArgs(x: x, y: y), speed), mode: .act, mapper: mapper, hooks: ExecutorHooks())
                let t1 = perfNowNs()
                clicksTotal.append(perfMs(t0, t1))
                if let down = await bench.waitMouseDown(timeout: 0.5) { clickArrive.append(perfMs(t0, down.ns)) }
                bench.noteSyntheticCursor()
            }
            // Keys only while the bench window verifiably owns the keyboard (never into the user's frontmost app).
            let keyboard = await bench.acquireKeyboard()
            if !keyboard { board.notes.append("actions/\(speed.rawValue): keyboard rows skipped, bench window could not become key") }
            for _ in 0..<iterations {
                guard keyboard, !bench.userInterrupted(), bench.ownsKeyboard else { break }
                bench.resetEvents()
                let t0 = perfNowNs()
                _ = await executor.execute(payload(.keyPress, ActionArgs(keys: ["a"]), speed), mode: .act, mapper: mapper, hooks: ExecutorHooks())
                keys.append(perfMs(t0, perfNowNs()))
                if let ns = await bench.waitKeys(count: 1, timeout: 0.5) { keyArrive.append(perfMs(t0, ns)) }
            }
            var typing: [Double] = [], perChar: [Double] = [], delivered = 0
            let text = "the quick brown fox jumps"
            for _ in 0..<5 {
                guard keyboard, !bench.userInterrupted(), bench.ownsKeyboard else { break }
                bench.resetEvents()
                let t0 = perfNowNs()
                _ = await executor.execute(payload(.typeText, ActionArgs(text: text), speed), mode: .act, mapper: mapper, hooks: ExecutorHooks())
                let ms = perfMs(t0, perfNowNs())
                typing.append(ms)
                perChar.append(ms / Double(text.count))
                _ = await bench.waitKeys(count: text.count, timeout: 1)
                delivered = bench.keyCount
            }
            let s = speed.rawValue
            board.add("actions", "mouse_move_\(s) (execute)", moves)
            board.add("actions", "mouse_click_\(s) (execute)", clicksTotal)
            board.add("actions", "mouse_click_\(s) (start→mouseDown in app)", clickArrive)
            board.add("actions", "key_press_\(s) (execute)", keys)
            board.add("actions", "key_press_\(s) (start→keyDown in app)", keyArrive)
            board.add("actions", "type_text_\(s) \(text.count) chars", typing, note: "\(delivered)/\(text.count) delivered")
            board.add("actions", "type_text_\(s) per char", perChar)
            // Paste crossover: a 45-char ASCII string typed key by key vs pasted (Fastest pastes ≥40).
            let savedMenu = NSApp.mainMenu
            NSApp.mainMenu = LiveSelfTest.pasteMenu()
            var pasteMs: [Double] = []
            let long = String(repeating: "abcde fghi", count: 5)[...].prefix(45)
            for _ in 0..<5 {
                guard keyboard, !bench.userInterrupted(), bench.ownsKeyboard else { break }
                bench.resetEvents()
                let t0 = perfNowNs()
                _ = await executor.execute(payload(.typeText, ActionArgs(text: String(long)), speed), mode: .act, mapper: mapper, hooks: ExecutorHooks())
                pasteMs.append(perfMs(t0, perfNowNs()))
            }
            NSApp.mainMenu = savedMenu
            board.add("actions", "type_text_\(s) 45 chars (\(InputPolicy.shouldPaste(String(long), speed: speed) ? "paste" : "typed"))", pasteMs)
        }
        // OS floor: one raw CGEvent click, no glide/holds.
        var raw: [Double] = []
        for _ in 0..<n {
            guard !bench.userInterrupted() else { break }
            let p = randomPoint()
            bench.resetEvents()
            let t0 = perfNowNs()
            DirectClicker.shared.click(at: p)
            if let down = await bench.waitMouseDown(timeout: 0.5) { raw.append(perfMs(t0, down.ns)) }
            bench.noteSyntheticCursor()
        }
        board.add("actions", "raw_cgevent_click (post→mouseDown)", raw, note: "OS delivery floor")
    }

    // MARK: Post-action change detection

    private static func detectSection(_ board: Board, bench: BenchWindow, engine: ScreenCaptureEngine, n: Int) async {
        guard await bench.present() else { return }
        for fps in [30, 60, 120] {
            do { try await engine.start(displayID: bench.display.id, fps: fps, includeOwnWindows: true) } catch {
                board.notes.append("detect: capture failed \(error.localizedDescription)")
                return
            }
            _ = await engine.frame(capturedAfter: .distantPast, timeout: 1)
            try? await Task.sleep(nanoseconds: 200_000_000)
            var pixel: [Double] = [], click: [Double] = [], misses = 0
            for i in 0..<max(20, n / 3) {
                let color = i % 2 == 0 ? BenchWindow.patchA : BenchWindow.patchB
                let (shownNs, shownDate) = bench.setPatch(color)
                if let seenNs = await bench.waitForColor(engine: engine, color: color, in: bench.patchGlobalRect, after: shownDate,
                                                         timeout: 0.5) {
                    pixel.append(perfMs(shownNs, seenNs))
                } else { misses += 1 }
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
            bench.togglePatchOnClick = true
            for _ in 0..<max(15, n / 5) {
                guard !bench.userInterrupted() else { break }
                let expected = bench.patchColor == BenchWindow.patchA ? BenchWindow.patchB : BenchWindow.patchA
                let after = Date()
                let t0 = perfNowNs()
                DirectClicker.shared.click(at: CGPoint(x: bench.patchGlobalRect.midX, y: bench.patchGlobalRect.midY))
                if let seen = await bench.waitForColor(engine: engine, color: expected, in: bench.patchGlobalRect, after: after, timeout: 0.5) {
                    click.append(perfMs(t0, seen))
                } else { misses += 1 }
                bench.noteSyntheticCursor()
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
            bench.togglePatchOnClick = false
            board.add("detect", "ui_commit→stream_frame_with_change @\(fps)fps", pixel, note: misses > 0 ? "\(misses) misses" : "")
            if let f = engine.latestFrame {
                board.notes.append(String(format: "timebase @%dfps: received − displayTime = %.2f ms (positive = displayed before delivery)",
                                          fps, MachClock.ms(from: f.displayNs, to: f.receivedNs)))
            }
            board.add("detect", "click_post→frame_with_change @\(fps)fps", click)
            await engine.stop()
        }

        // The shipped post-action path: daemon sleeps `settle`, sends request_frame, and the app waits for a frame captured
        // after (request − 50 ms) with timeout settle+250 ms. On a screen that stopped changing this always times out.
        try? await engine.start(displayID: bench.display.id, fps: 30, includeOwnWindows: true)
        _ = await engine.frame(capturedAfter: .distantPast, timeout: 1)
        for speed in [SpeedMode.normal, .fastest] {
            let settle = ExecutionPacing.forSpeed(speed).settle
            var waits: [Double] = [], totals: [Double] = [], fresh = 0
            let iterations = 10
            for i in 0..<iterations {
                let (t0, _) = bench.setPatch(i % 2 == 0 ? BenchWindow.patchA : BenchWindow.patchB) // the action's UI effect
                try? await Task.sleep(nanoseconds: UInt64(settle * 1e9))                            // daemon settle
                let requested = Date()
                let w0 = perfNowNs()
                let frame = await engine.frame(capturedAfter: requested.addingTimeInterval(-0.05), timeout: settle + 0.25)
                let w1 = perfNowNs()
                if let frame, frame.capturedAt > requested.addingTimeInterval(-0.05) { fresh += 1 }
                waits.append(perfMs(w0, w1))
                totals.append(perfMs(t0, w1))
            }
            board.add("detect", "phase1_post_action_frame_wait_\(speed.rawValue)", waits,
                      note: "\(fresh)/\(iterations) fresh; timeout \(Int((settle + 0.25) * 1000)) ms (30 fps, Date look-back)")
            board.add("detect", "phase1_ui_change→frame_picked_\(speed.rawValue)", totals, note: "incl. daemon settle \(Int(settle * 1000)) ms")
        }
        await engine.stop()

        // Phase 2 production: post_action_push. A real executor click toggles the patch (UI reacts) or lands on empty
        // canvas (no reaction); `settledFrame` runs from the executor's last input. No daemon sleep, no request RTT.
        try? await engine.start(displayID: bench.display.id, fps: ScreenCaptureEngine.defaultFPS, includeOwnWindows: true)
        _ = await engine.frame(capturedAfter: .distantPast, timeout: 1)
        let executor = ActionExecutor()
        let mapper = bench.display.mapper
        func norm(_ p: CGPoint) -> ActionArgs {
            let b = mapper.displayBounds
            return ActionArgs(x: Double((p.x - b.minX) / b.width * 1000), y: Double((p.y - b.minY) / b.height * 1000))
        }
        bench.togglePatchOnClick = true
        for (label, reacts) in [("ui_reacts", true), ("no_visual_change", false)] {
            for speed in [SpeedMode.normal, .fastest] {
                var settles: [Double] = [], toFrame: [Double] = [], settledCount = 0, changedCount = 0, total = 0
                for _ in 0..<15 {
                    guard !bench.userInterrupted() else { break }
                    let r = bench.canvasGlobalRect
                    let point = reacts ? CGPoint(x: bench.patchGlobalRect.midX, y: bench.patchGlobalRect.midY)
                                       : CGPoint(x: r.maxX - 80, y: r.maxY - 80)
                    _ = await executor.execute(ActionExecutePayload(batchId: "push", speed: speed, stopOnUiChange: false, actions: [
                        ActionSpec(actionId: "a", tool: .mouseClick, args: norm(point)),
                    ]), mode: .act, mapper: mapper, hooks: ExecutorHooks())
                    let lastInput = executor.lastInputNs
                    let resultSentNs = perfNowNs() // action.result would be sent here
                    let settled = await engine.settledFrame(afterInputNs: lastInput, cap: 0.12)
                    let doneNs = perfNowNs()
                    total += 1
                    if settled.settled { settledCount += 1 }
                    if settled.changed { changedCount += 1 }
                    settles.append(settled.settleMs)
                    toFrame.append(perfMs(resultSentNs, doneNs))
                    bench.noteSyntheticCursor()
                    try? await Task.sleep(nanoseconds: 80_000_000)
                }
                board.add("detect", "push_\(label)_\(speed.rawValue) last_input→settled_frame", settles,
                          note: "settled \(settledCount)/\(total), changed \(changedCount)/\(total), cap 120 ms")
                board.add("detect", "push_\(label)_\(speed.rawValue) action.result→frame_ready", toFrame)
            }
        }
        // v1 daemon (no capture_after): daemon sleeps settle, then request_frame; the app now settles on its input time.
        for speed in [SpeedMode.normal, .fastest] {
            let settle = ExecutionPacing.forSpeed(speed).settle
            var waits: [Double] = [], frames: [Int] = [], unsettled = 0
            for _ in 0..<10 {
                guard !bench.userInterrupted() else { break }
                _ = await executor.execute(ActionExecutePayload(batchId: "v1", speed: speed, stopOnUiChange: false, actions: [
                    ActionSpec(actionId: "a", tool: .mouseClick, args: norm(CGPoint(x: bench.patchGlobalRect.midX, y: bench.patchGlobalRect.midY))),
                ]), mode: .act, mapper: mapper, hooks: ExecutorHooks())
                let lastInput = executor.lastInputNs
                try? await Task.sleep(nanoseconds: UInt64(settle * 1e9))
                let w0 = perfNowNs()
                let result = await engine.settledFrame(afterInputNs: lastInput, cap: settle + 0.25)
                waits.append(perfMs(w0, perfNowNs()))
                frames.append(result.changedFrames)
                if !result.settled { unsettled += 1 }
                bench.noteSyntheticCursor()
            }
            board.add("detect", "v1_request_frame_wait_\(speed.rawValue) (after daemon settle)", waits,
                      note: "unsettled \(unsettled)/\(waits.count), changed frames per wait \(frames)")
        }
        bench.togglePatchOnClick = false
        await engine.stop()
    }

    // MARK: Reaction arena

    private enum Driver: String { case executorFastest = "executor_fastest", reflexDirect = "reflex_direct" }

    private static func arenaSection(_ board: Board, bench: BenchWindow, engine: ScreenCaptureEngine) async {
        guard await bench.present() else { return }
        do { try await engine.start(displayID: bench.display.id, fps: 120, includeOwnWindows: true) } catch {
            board.notes.append("arena: capture failed \(error.localizedDescription)")
            return
        }
        _ = await engine.frame(capturedAfter: .distantPast, timeout: 1)
        // Delivery-latency mystery (Phase 1: 16.3 ms in the actions section vs 1.0 ms in the arena): same raw click,
        // now with the 120 fps stream running.
        var rawWithStream: [Double] = []
        for _ in 0..<30 {
            guard !bench.userInterrupted() else { break }
            let r = bench.canvasGlobalRect.insetBy(dx: 80, dy: 80)
            bench.resetEvents()
            let t0 = perfNowNs()
            DirectClicker.shared.click(at: CGPoint(x: .random(in: r.minX...r.maxX), y: .random(in: r.minY...r.maxY)))
            if let down = await bench.waitMouseDown(timeout: 0.5) { rawWithStream.append(perfMs(t0, down.ns)) }
            bench.noteSyntheticCursor()
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        board.add("arena", "raw_cgevent_click with 120 fps stream running", rawWithStream, note: "compare actions/raw_cgevent_click")
        let executor = ActionExecutor()
        struct Mode { let name: String; let trials: Int; let size: CGFloat; let distractors: Int; let rapid: Bool }
        let modes = [
            Mode(name: "single", trials: 20, size: 60, distractors: 0, rapid: false),
            Mode(name: "rapid_sequential", trials: 40, size: 50, distractors: 0, rapid: true),
            Mode(name: "color_cued", trials: 20, size: 50, distractors: 4, rapid: false),
            Mode(name: "small_16px", trials: 20, size: 16, distractors: 0, rapid: false),
        ]
        var arenaJSON: [JSONValue] = []
        for driver in [Driver.executorFastest, .reflexDirect] {
            for mode in modes {
                var reaction: [Double] = [], detection: [Double] = [], action: [Double] = []
                var hits = 0, attempts = 0, firstShown: UInt64 = 0, lastClick: UInt64 = 0
                var previousTarget: CGRect?, staleRejected = 0
                for _ in 0..<mode.trials {
                    guard !bench.userInterrupted() else {
                        board.notes.append("arena interrupted by user input")
                        break
                    }
                    if !mode.rapid { try? await Task.sleep(nanoseconds: UInt64.random(in: 200_000_000...500_000_000)) }
                    let target = bench.spawn(size: mode.size, distractors: mode.distractors)
                    if firstShown == 0 { firstShown = target.shownNs }
                    attempts += 1
                    bench.resetEvents()
                    let staleBefore = bench.staleFrames
                    // A frame captured just after the commit can still show the previous target (compositor lag):
                    // skip blobs at the old spot, like a reactive engine must reject a stale signature.
                    guard let seen = await bench.findColor(engine: engine, color: BenchWindow.targetColor, in: bench.canvasGlobalRect,
                                                           after: target.shownDate, timeout: 1.0,
                                                           rejecting: previousTarget?.insetBy(dx: -4, dy: -4)) else { continue }
                    staleRejected += bench.staleFrames - staleBefore
                    previousTarget = target.rect
                    let detectedNs = perfNowNs()
                    switch driver {
                    case .reflexDirect:
                        DirectClicker.shared.click(at: seen)
                    case .executorFastest:
                        let b = bench.display.quartzBounds
                        let args = ActionArgs(x: Double((seen.x - b.minX) / b.width * 1000), y: Double((seen.y - b.minY) / b.height * 1000))
                        _ = await executor.execute(ActionExecutePayload(batchId: "arena", speed: .fastest, stopOnUiChange: false, actions: [
                            ActionSpec(actionId: "a", tool: .mouseClick, args: args),
                        ]), mode: .act, mapper: bench.display.mapper, hooks: ExecutorHooks())
                    }
                    guard let down = await bench.waitMouseDown(timeout: 1.0) else { continue }
                    bench.noteSyntheticCursor()
                    reaction.append(perfMs(target.shownNs, down.ns))
                    detection.append(perfMs(target.shownNs, detectedNs))
                    action.append(perfMs(detectedNs, down.ns))
                    lastClick = down.ns
                    if target.rect.insetBy(dx: -1, dy: -1).contains(down.global) { hits += 1 }
                    bench.clearTargets()
                }
                let accuracy = attempts > 0 ? Double(hits) / Double(attempts) * 100 : 0
                let span = perfMs(firstShown, lastClick)
                let cpmObserved = mode.rapid && span > 0 ? Double(reaction.count) / span * 60_000 : 0
                let cpmBound = PerfStats(reaction).mean > 0 ? 60_000 / PerfStats(reaction).mean : 0
                let label = "\(driver.rawValue)/\(mode.name)"
                board.add("arena", "\(label) reaction", reaction,
                          note: String(format: "hit %.0f%% (%d/%d), %@ clicks/min", accuracy, hits, attempts,
                                       mode.rapid ? String(format: "%.0f observed", cpmObserved) : String(format: "%.0f bound", cpmBound))
                            + (staleRejected > 0 ? ", \(staleRejected) stale" : ""))
                board.add("arena", "\(label) detect (shown→frame)", detection)
                board.add("arena", "\(label) act (frame→mouseDown)", action)
                arenaJSON.append(["driver": .string(driver.rawValue), "mode": .string(mode.name), "target_px": .of(Double(mode.size)),
                                  "distractors": .of(mode.distractors), "reaction": PerfStats(reaction).json,
                                  "detect": PerfStats(detection).json, "act": PerfStats(action).json, "hits": .of(hits),
                                  "attempts": .of(attempts), "accuracy_pct": .of(accuracy), "clicks_per_min_observed": .of(cpmObserved),
                                  "clicks_per_min_reaction_bound": .of(cpmBound)])
            }
        }
        arenaJSON += await reactiveEngineArena(board, bench: bench, engine: engine,
                                               modes: modes.map { ($0.name, $0.trials, $0.size, $0.distractors, $0.rapid) })
        arenaJSON += await reactiveModesArena(board, bench: bench, engine: engine)
        board.facts["arena"] = .array(arenaJSON)
        await engine.stop()
    }

    /// Every ReactiveTargetEngine detector live on the bench window: diff_centroid (white square on the static canvas),
    /// template_match (pattern captured from a basis shown at start), text_match (Vision, "CLICK ME" label) and
    /// ax_appear (a real NSButton "Allow" appearing). color_blob is the `reactive_engine/*` rows above.
    private static func reactiveModesArena(_ board: Board, bench: BenchWindow, engine: ScreenCaptureEngine) async -> [JSONValue] {
        let executor = ActionExecutor()
        let reactive = ReactiveTargetEngine(capture: engine, executor: executor, ax: AXSnapshotter())
        let display = bench.display
        let viewport = display.quartzBounds
        func norm(_ r: CGRect) -> [Int] {
            [Int((r.minX - viewport.minX) / viewport.width * 1000), Int((r.minY - viewport.minY) / viewport.height * 1000),
             Int(((r.maxX - viewport.minX) / viewport.width * 1000).rounded(.up)), Int(((r.maxY - viewport.minY) / viewport.height * 1000).rounded(.up))]
        }
        let canvas = bench.canvasGlobalRect
        let roi = [norm(canvas)[0] + 1, norm(canvas)[1] + 1, norm(canvas)[2] - 1, norm(canvas)[3] - 1]
        let ended = OSAllocatedUnfairLock<ReactiveEndedPayload?>(initialState: nil)
        reactive.onEnded = { payload in ended.withLock { $0 = payload } }
        struct ModeRun {
            let name: String
            let mode: ReactiveMode
            let signature: ReactiveSignature
            let kind: BenchWindow.TargetKind
            let size: CGSize
        }
        let patternSize = CGSize(width: 120, height: 48)
        var runs = [
            ModeRun(name: "diff_centroid", mode: .diffCentroid, signature: ReactiveSignature(minAreaPx: 400, maxAreaPx: 40_000, diffThreshold: 40),
                    kind: .square(BGRAColor(r: 245, g: 245, b: 245)), size: CGSize(width: 50, height: 50)),
            ModeRun(name: "template_match", mode: .templateMatch, signature: ReactiveSignature(tolerance: 24), kind: .pattern, size: patternSize),
            ModeRun(name: "text_match", mode: .textMatch, signature: ReactiveSignature(text: "click me"), kind: .text("CLICK ME"),
                    size: CGSize(width: 170, height: 44)),
            ModeRun(name: "ax_appear", mode: .axAppear, signature: ReactiveSignature(axRole: "AXButton", axLabel: "Allow"), kind: .button("Allow"),
                    size: CGSize(width: 110, height: 32)),
        ]
        if !AXIsProcessTrusted() { runs.removeLast() }
        var out: [JSONValue] = []
        for run in runs {
            guard !bench.userInterrupted() else { break }
            // ax_appear searches the frontmost app and every mode clicks into the bench: it must be frontmost.
            guard await bench.acquireKeyboard() else {
                board.notes.append("arena.modes/\(run.name): skipped, bench window could not become frontmost")
                continue
            }
            ended.withLock { $0 = nil }
            bench.clearTargets()
            var signature = run.signature
            if run.mode == .templateMatch {
                let basis = bench.showBasis(size: patternSize)
                try? await Task.sleep(nanoseconds: 200_000_000) // the stream must hold the basis
                signature.templateRoi = norm(basis)
            }
            let trials = 12
            let start = ReactiveStartPayload(reactiveId: "arena-\(run.name)", displayId: display.id, roi: roi, mode: run.mode,
                                             signature: signature, action: ReactiveActionSpec(tool: .mouseClick), cooldownMs: 0,
                                             stableFrames: 1, maxActions: trials, maxCpm: 6000, timeoutMs: 60_000,
                                             stopOn: ReactiveStopOn(count: trials))
            guard case .success(let limits) = ReactiveLimits.validate(start, mode: .act) else { continue }
            reactive.start(ReactiveTargetEngine.Context(start: start, limits: limits, viewport: viewport, displayID: display.id,
                                                        blocklist: SensitiveAppBlocklist(), maskSecureFields: false, secureRects: []))
            if run.mode == .templateMatch {
                // begin() captures the template from the latest frame within ~1 ms of start(); then hide the basis at
                // once, or any repaint in the next 150 ms (other activity on this display) gets the basis clicked.
                try? await Task.sleep(nanoseconds: 30_000_000)
                bench.clearTargets()
            }
            try? await Task.sleep(nanoseconds: 150_000_000) // diff baseline / AX observer armed / basis gone
            var reaction: [Double] = [], hits = 0, attempts = 0
            // Extra clicks per trial beyond the first: on the (still visible) target vs where it used to be.
            var extraOnTarget = 0, extraOffTarget = 0, previous: CGRect?, missOffsets: [JSONValue] = []
            func tallyExtras() {
                guard let rect = previous else { return }
                for down in bench.recordedMouseDowns.dropFirst() {
                    if rect.insetBy(dx: -2, dy: -2).contains(down.global) { extraOnTarget += 1 } else { extraOffTarget += 1 }
                }
            }
            for _ in 0..<trials {
                guard !bench.userInterrupted() else {
                    reactive.abort(.userOverride)
                    break
                }
                try? await Task.sleep(nanoseconds: UInt64.random(in: 300_000_000...600_000_000))
                tallyExtras()
                bench.resetEvents()
                let target = bench.spawn(run.kind, size: run.size)
                previous = target.rect
                attempts += 1
                guard let down = await bench.waitMouseDown(timeout: 1.5) else { continue }
                bench.noteSyntheticCursor()
                reaction.append(perfMs(target.shownNs, down.ns))
                if target.rect.insetBy(dx: -2, dy: -2).contains(down.global) { hits += 1 } else {
                    // Where a miss landed relative to the target (diagnoses detector offsets vs foreign changes).
                    missOffsets.append(.array([.of(Double(Int(down.global.x - target.rect.midX))), .of(Double(Int(down.global.y - target.rect.midY))),
                                               .of(Double(Int(target.rect.width))), .of(Double(Int(target.rect.height)))]))
                }
                try? await Task.sleep(nanoseconds: 60_000_000)
                bench.clearTargets()
            }
            bench.clearTargets()
            for _ in 0..<60 where ended.withLock({ $0 }) == nil { try? await Task.sleep(nanoseconds: 10_000_000) }
            tallyExtras()
            if ended.withLock({ $0 }) == nil { reactive.abort(.cancelled) }
            for _ in 0..<60 where ended.withLock({ $0 }) == nil { try? await Task.sleep(nanoseconds: 10_000_000) }
            let summary = ended.withLock { $0 }
            let accuracy = attempts > 0 ? Double(hits) / Double(attempts) * 100 : 0
            let mean = PerfStats(reaction).mean
            board.add("arena.modes", "reactive_engine/\(run.name) reaction", reaction,
                      note: String(format: "hit %.0f%% (%d/%d), %.0f clicks/min bound; engine %@ actions=%d stale=%d content→post p50=%.1f ms; extra clicks on-target=%d off-target=%d",
                                   accuracy, hits, attempts, mean > 0 ? 60_000 / mean : 0, summary?.reason.rawValue ?? "?",
                                   summary?.actions ?? 0, summary?.staleRejected ?? 0, summary?.reactionP50Ms ?? 0, extraOnTarget, extraOffTarget))
            out.append(["driver": "reactive_engine", "mode": .string(run.name), "reaction": PerfStats(reaction).json, "hits": .of(hits),
                        "extra_clicks_on_target": .of(extraOnTarget), "extra_clicks_off_target": .of(extraOffTarget),
                        "miss_dx_dy_w_h": .array(missOffsets),
                        "reaction_ms_by_trial": .array(reaction.map { .of(($0 * 10).rounded() / 10) }),
                        "attempts": .of(attempts), "accuracy_pct": .of(accuracy), "engine_reason": .of(summary?.reason.rawValue),
                        "engine_actions": .of(summary?.actions), "engine_stale_rejected": .of(summary?.staleRejected),
                        "engine_reaction_p50_ms": .of(summary?.reactionP50Ms)])
        }
        return out
    }

    /// The production ReactiveTargetEngine (color_blob, full-canvas ROI) driving the arena: one run per mode,
    /// reaction measured by the bench window (target committed → mouseDown received), plus the engine's own stats.
    private static func reactiveEngineArena(_ board: Board, bench: BenchWindow, engine: ScreenCaptureEngine,
                                            modes: [(name: String, trials: Int, size: CGFloat, distractors: Int, rapid: Bool)]) async -> [JSONValue] {
        let executor = ActionExecutor()
        let reactive = ReactiveTargetEngine(capture: engine, executor: executor, ax: AXSnapshotter())
        let display = bench.display
        let viewport = display.quartzBounds
        let canvas = bench.canvasGlobalRect
        let roi = [Int((canvas.minX - viewport.minX) / viewport.width * 1000) + 1, Int((canvas.minY - viewport.minY) / viewport.height * 1000) + 1,
                   Int((canvas.maxX - viewport.minX) / viewport.width * 1000) - 1, Int((canvas.maxY - viewport.minY) / viewport.height * 1000) - 1]
        let ended = OSAllocatedUnfairLock<ReactiveEndedPayload?>(initialState: nil)
        reactive.onEnded = { payload in ended.withLock { $0 = payload } }
        var out: [JSONValue] = []
        for mode in modes {
            guard !bench.userInterrupted() else { break }
            ended.withLock { $0 = nil }
            let rgb = [Int(BenchWindow.targetColor.r), Int(BenchWindow.targetColor.g), Int(BenchWindow.targetColor.b)]
            let start = ReactiveStartPayload(
                reactiveId: "arena-\(mode.name)", displayId: display.id, roi: roi, mode: .colorBlob,
                signature: ReactiveSignature(rgb: rgb, tolerance: 28, minAreaPx: 16, maxAreaPx: 20000),
                action: ReactiveActionSpec(tool: .mouseClick), cooldownMs: 0, stableFrames: 1, maxActions: mode.trials,
                maxCpm: 6000, timeoutMs: 60_000, stopOn: ReactiveStopOn(count: mode.trials))
            guard case .success(let limits) = ReactiveLimits.validate(start, mode: .act) else { continue }
            reactive.start(ReactiveTargetEngine.Context(start: start, limits: limits, viewport: viewport, displayID: display.id,
                                                        blocklist: SensitiveAppBlocklist(), maskSecureFields: false, secureRects: []))
            var reaction: [Double] = [], hits = 0, attempts = 0, firstShown: UInt64 = 0, lastClick: UInt64 = 0
            for _ in 0..<mode.trials {
                guard !bench.userInterrupted() else {
                    reactive.abort(.userOverride)
                    break
                }
                if !mode.rapid { try? await Task.sleep(nanoseconds: UInt64.random(in: 200_000_000...500_000_000)) }
                bench.resetEvents()
                let target = bench.spawn(size: mode.size, distractors: mode.distractors)
                if firstShown == 0 { firstShown = target.shownNs }
                attempts += 1
                guard let down = await bench.waitMouseDown(timeout: 1.0) else { continue }
                bench.noteSyntheticCursor()
                reaction.append(perfMs(target.shownNs, down.ns))
                lastClick = down.ns
                if target.rect.insetBy(dx: -1, dy: -1).contains(down.global) { hits += 1 }
                bench.clearTargets()
            }
            bench.clearTargets()
            for _ in 0..<50 where ended.withLock({ $0 }) == nil { try? await Task.sleep(nanoseconds: 10_000_000) }
            if ended.withLock({ $0 }) == nil { reactive.abort(.cancelled) }
            for _ in 0..<50 where ended.withLock({ $0 }) == nil { try? await Task.sleep(nanoseconds: 10_000_000) }
            let summary = ended.withLock { $0 }
            let accuracy = attempts > 0 ? Double(hits) / Double(attempts) * 100 : 0
            let span = perfMs(firstShown, lastClick)
            let cpmObserved = mode.rapid && span > 0 ? Double(reaction.count) / span * 60_000 : 0
            let mean = PerfStats(reaction).mean
            board.add("arena", "reactive_engine/\(mode.name) reaction", reaction,
                      note: String(format: "hit %.0f%% (%d/%d), %@ clicks/min; engine: %@ actions=%d stale=%d p50=%.1f ms",
                                   accuracy, hits, attempts,
                                   mode.rapid ? String(format: "%.0f observed", cpmObserved) : String(format: "%.0f bound", mean > 0 ? 60_000 / mean : 0),
                                   summary?.reason.rawValue ?? "?", summary?.actions ?? 0, summary?.staleRejected ?? 0, summary?.reactionP50Ms ?? 0))
            out.append(["driver": "reactive_engine", "mode": .string(mode.name), "target_px": .of(Double(mode.size)),
                        "reaction": PerfStats(reaction).json, "hits": .of(hits), "attempts": .of(attempts), "accuracy_pct": .of(accuracy),
                        "clicks_per_min_observed": .of(cpmObserved), "engine_reason": .of(summary?.reason.rawValue),
                        "engine_actions": .of(summary?.actions), "engine_stale_rejected": .of(summary?.staleRejected),
                        "engine_reaction_p50_ms": .of(summary?.reactionP50Ms), "engine_reaction_p95_ms": .of(summary?.reactionP95Ms)])
        }
        return out
    }

    private static func kb(_ bytes: Int) -> String { String(format: "%.1f KB", Double(bytes) / 1024) }
}

// MARK: - Live input gate (system authentication dialogs)

extension LiveInputGate {
    /// Shared by --perf-bench, --live-selftest and DirectClicker; reset at the start of each harness run.
    static let harness = LiveInputGate { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }
}

// MARK: - Direct clicker (reflex ceiling: no glide, no holds)

final class DirectClicker: @unchecked Sendable {
    static let shared = DirectClicker()
    private let source: CGEventSource?

    private init() {
        source = CGEventSource(stateID: .combinedSessionState)
        source?.userData = SyntheticEventTag.magic
        source?.localEventsSuppressionInterval = 0
    }

    func click(at point: CGPoint) {
        guard LiveInputGate.harness.clear("raw CGEvent click") else { return }
        for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left) else { continue }
            if type != .mouseMoved { event.setIntegerValueField(.mouseEventClickState, value: 1) }
            event.setIntegerValueField(.eventSourceUserData, value: SyntheticEventTag.magic)
            event.post(tap: .cghidEventTap)
        }
    }
}

// MARK: - Bench window

@MainActor
final class BenchWindow {
    static let targetColor = BGRAColor(r: 230, g: 30, b: 40)
    static let distractorColor = BGRAColor(r: 40, g: 110, b: 230)
    static let patchA = BGRAColor(r: 20, g: 200, b: 60)
    static let patchB = BGRAColor(r: 220, g: 40, b: 220)

    struct MouseDown { let global: CGPoint; let ns: UInt64 }
    struct Target { let rect: CGRect; let shownNs: UInt64; let shownDate: Date }

    let display: DisplayInfo
    private let window: NSWindow
    private let canvas = BenchCanvas()
    private let patch = NSView()
    private var targets: [NSView] = []
    /// Previous target (canvas coords): new targets never overlap it, so a stale frame cannot be mistaken for the new one.
    private var lastTargetViewRect: NSRect?
    private var mouseDowns: [MouseDown] = []
    private(set) var keyCount = 0
    private var lastKeyNs: UInt64 = 0
    private var lastSyntheticCursor: CGPoint?
    private var interrupted = false
    /// Frames whose only match was the previous target (stale content after a commit).
    private(set) var staleFrames = 0
    private var escMonitor: Any?
    private(set) var patchColor = BenchWindow.patchA
    var togglePatchOnClick = false

    init() {
        let primary = DisplayCatalog.all().first { $0.quartzBounds.origin == .zero } ?? DisplayCatalog.all()[0]
        display = primary
        let size = NSSize(width: 1100, height: 700)
        let frame = NSRect(x: primary.cocoaFrame.midX - size.width / 2, y: primary.cocoaFrame.midY - size.height / 2,
                           width: size.width, height: size.height)
        window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "OpenDive perf bench (press Esc or move the mouse to stop)"
        window.isReleasedWhenClosed = false
        window.level = .floating
        canvas.frame = NSRect(origin: .zero, size: size)
        canvas.wantsLayer = true
        canvas.layer?.backgroundColor = NSColor(white: 0.12, alpha: 1).cgColor
        window.contentView = canvas
        patch.frame = NSRect(x: 20, y: 20, width: 80, height: 80)
        patch.wantsLayer = true
        patch.layer?.backgroundColor = Self.cg(Self.patchA)
        canvas.addSubview(patch)
        canvas.onMouseDown = { [weak self] global, ns in
            guard let self else { return }
            self.mouseDowns.append(MouseDown(global: global, ns: ns))
            if self.togglePatchOnClick, self.patchGlobalRect.contains(global) {
                _ = self.setPatch(self.patchColor == Self.patchA ? Self.patchB : Self.patchA)
            }
        }
        canvas.onKeyDown = { [weak self] ns in
            self?.keyCount += 1
            self?.lastKeyNs = ns
        }
        escMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            if event.keyCode == 53 { Task { @MainActor in self?.interrupted = true } }
        }
    }

    func close() {
        if let escMonitor { NSEvent.removeMonitor(escMonitor) }
        window.orderOut(nil)
    }

    func present() async -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvas)
        try? await Task.sleep(nanoseconds: 500_000_000)
        return window.isVisible
    }

    /// Focus the canvas and wait until the system agrees OpenDive is frontmost with this window key.
    func acquireKeyboard() async -> Bool { await KeyboardFocusGuard.acquire(window, responder: canvas) }

    /// Re-checked before every keyboard action: the user may have clicked another app mid-loop.
    var ownsKeyboard: Bool { KeyboardFocusGuard.ownsKeyboard(window) }

    private static func cg(_ c: BGRAColor) -> CGColor {
        CGColor(srgbRed: CGFloat(c.r) / 255, green: CGFloat(c.g) / 255, blue: CGFloat(c.b) / 255, alpha: 1)
    }

    /// Quartz global rect of a canvas subview frame (canvas is flipped: top-left origin).
    private func globalRect(_ viewRect: NSRect) -> CGRect {
        let inWindow = canvas.convert(viewRect, to: nil)
        let cocoa = window.convertToScreen(inWindow)
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? 0
        return CGRect(x: cocoa.minX, y: primaryMaxY - cocoa.maxY, width: cocoa.width, height: cocoa.height)
    }

    var canvasGlobalRect: CGRect { globalRect(canvas.bounds) }
    var patchGlobalRect: CGRect { globalRect(patch.frame) }

    @discardableResult
    func setPatch(_ color: BGRAColor) -> (UInt64, Date) {
        patchColor = color
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        patch.layer?.backgroundColor = Self.cg(color)
        CATransaction.commit()
        CATransaction.flush()
        return (perfNowNs(), Date())
    }

    func spawn(size: CGFloat, distractors: Int) -> Target {
        clearTargets()
        let bounds = canvas.bounds.insetBy(dx: 40, dy: 40)
        var placed: [NSRect] = [patch.frame.insetBy(dx: -20, dy: -20)] + (lastTargetViewRect.map { [$0.insetBy(dx: -20, dy: -20)] } ?? [])
        func place(_ s: CGFloat) -> NSRect {
            for _ in 0..<50 {
                let r = NSRect(x: .random(in: bounds.minX...(bounds.maxX - s)), y: .random(in: bounds.minY...(bounds.maxY - s)), width: s, height: s)
                if !placed.contains(where: { $0.insetBy(dx: -12, dy: -12).intersects(r) }) { return r }
            }
            return NSRect(x: bounds.midX, y: bounds.midY, width: s, height: s)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for _ in 0..<distractors {
            let r = place(size)
            placed.append(r)
            addTarget(r, color: Self.distractorColor)
        }
        let rect = place(size)
        addTarget(rect, color: Self.targetColor)
        lastTargetViewRect = rect
        CATransaction.commit()
        CATransaction.flush()
        return Target(rect: globalRect(rect), shownNs: perfNowNs(), shownDate: Date())
    }

    enum TargetKind {
        case square(BGRAColor)
        case pattern
        case text(String)
        case button(String)
    }

    /// One target of `kind` at a random free spot (5-mode arena). Buttons report their own mouseDown.
    func spawn(_ kind: TargetKind, size: CGSize) -> Target {
        clearTargets()
        let bounds = canvas.bounds.insetBy(dx: 40, dy: 40)
        let avoid = [patch.frame.insetBy(dx: -20, dy: -20)] + (lastTargetViewRect.map { [$0.insetBy(dx: -20, dy: -20)] } ?? [])
        var rect = NSRect(x: bounds.midX, y: bounds.midY, width: size.width, height: size.height)
        for _ in 0..<50 {
            let r = NSRect(x: .random(in: bounds.minX...(bounds.maxX - size.width)), y: .random(in: bounds.minY...(bounds.maxY - size.height)),
                           width: size.width, height: size.height)
            if !avoid.contains(where: { $0.intersects(r) }) { rect = r; break }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let view = makeView(kind, frame: rect)
        canvas.addSubview(view)
        targets.append(view)
        lastTargetViewRect = rect
        CATransaction.commit()
        CATransaction.flush()
        view.displayIfNeeded()
        CATransaction.flush()
        return Target(rect: globalRect(rect), shownNs: perfNowNs(), shownDate: Date())
    }

    /// Shows the template-match basis pattern at a fixed spot and returns its Quartz global rect.
    func showBasis(size: CGSize) -> CGRect {
        let rect = NSRect(x: canvas.bounds.midX - size.width / 2, y: 30, width: size.width, height: size.height)
        let view = makeView(.pattern, frame: rect)
        canvas.addSubview(view)
        targets.append(view)
        view.displayIfNeeded()
        CATransaction.flush()
        return globalRect(rect)
    }

    private func makeView(_ kind: TargetKind, frame: NSRect) -> NSView {
        switch kind {
        case .square(let color):
            let view = NSView(frame: frame)
            view.wantsLayer = true
            view.layer?.backgroundColor = Self.cg(color)
            return view
        case .pattern:
            return PatternTargetView(frame: frame)
        case .text(let text):
            return TextTargetView(frame: frame, text: text)
        case .button(let title):
            let button = BenchButton(frame: frame)
            button.title = title
            button.bezelStyle = .rounded
            button.onMouseDown = { [weak self] global, ns in self?.recordMouseDown(global, ns) }
            return button
        }
    }

    private func recordMouseDown(_ global: CGPoint, _ ns: UInt64) {
        mouseDowns.append(MouseDown(global: global, ns: ns))
    }

    private func addTarget(_ rect: NSRect, color: BGRAColor) {
        let view = NSView(frame: rect)
        view.wantsLayer = true
        view.layer?.backgroundColor = Self.cg(color)
        canvas.addSubview(view)
        targets.append(view)
    }

    func clearTargets() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        targets.forEach { $0.removeFromSuperview() }
        targets.removeAll()
        CATransaction.commit()
        CATransaction.flush()
    }

    /// Every mouseDown since the last `resetEvents()` (arena: extra clicks the engine posted on one target).
    var recordedMouseDowns: [MouseDown] { mouseDowns }

    func resetEvents() {
        mouseDowns.removeAll()
        keyCount = 0
    }

    func waitMouseDown(timeout: TimeInterval) async -> MouseDown? {
        let deadline = perfNowNs() + UInt64(timeout * 1e9)
        while perfNowNs() < deadline {
            if let first = mouseDowns.first { return first }
            try? await Task.sleep(nanoseconds: 500_000)
        }
        return nil
    }

    func waitKeys(count: Int, timeout: TimeInterval) async -> UInt64? {
        let deadline = perfNowNs() + UInt64(timeout * 1e9)
        while perfNowNs() < deadline {
            if keyCount >= count { return lastKeyNs }
            try? await Task.sleep(nanoseconds: 500_000)
        }
        return nil
    }

    func noteSyntheticCursor() { lastSyntheticCursor = CGEvent(source: nil)?.location }

    /// True when the user pressed Esc or moved the physical mouse away from where we last put it.
    func userInterrupted() -> Bool {
        if interrupted { return true }
        if !LiveInputGate.harness.clear("next bench input") {
            interrupted = true // system auth dialog: stop every bench loop (reason is in the gate)
            return true
        }
        if let last = lastSyntheticCursor, let now = CGEvent(source: nil)?.location, hypot(now.x - last.x, now.y - last.y) > 4 {
            interrupted = true
        }
        return interrupted
    }

    /// Waits for the first stream frame after `after` in which `color` appears inside `rect`; returns detection time.
    func waitForColor(engine: ScreenCaptureEngine, color: BGRAColor, in rect: CGRect, after: Date, timeout: TimeInterval) async -> UInt64? {
        await scan(engine: engine, color: color, in: rect, after: after, timeout: timeout).map(\.ns)
    }

    /// Same, returning the blob centroid as a Quartz global point.
    func findColor(engine: ScreenCaptureEngine, color: BGRAColor, in rect: CGRect, after: Date, timeout: TimeInterval,
                   rejecting stale: CGRect? = nil) async -> CGPoint? {
        await scan(engine: engine, color: color, in: rect, after: after, timeout: timeout, rejecting: stale).map(\.point)
    }

    private func scan(engine: ScreenCaptureEngine, color: BGRAColor, in rect: CGRect, after: Date,
                      timeout: TimeInterval, rejecting stale: CGRect? = nil) async -> (point: CGPoint, ns: UInt64)? {
        let deadline = Date().addingTimeInterval(timeout)
        var cursor = after
        let bounds = display.quartzBounds
        while Date() < deadline {
            guard let frame = await engine.frame(capturedAfter: cursor, timeout: deadline.timeIntervalSinceNow),
                  frame.capturedAt > cursor else { return nil }
            cursor = frame.capturedAt
            let pb = frame.pixelBuffer
            let width = CVPixelBufferGetWidth(pb), height = CVPixelBufferGetHeight(pb)
            let sx = CGFloat(width) / bounds.width, sy = CGFloat(height) / bounds.height
            let roi = CGRect(x: (rect.minX - bounds.minX) * sx, y: (rect.minY - bounds.minY) * sy, width: rect.width * sx, height: rect.height * sy)
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            let blob = CVPixelBufferGetBaseAddress(pb).flatMap {
                ColorBlobFinder.find(base: $0, width: width, height: height, bytesPerRow: CVPixelBufferGetBytesPerRow(pb), color: color,
                                     tolerance: 28, roi: roi, stride: 2, minSamples: 4)
            }
            CVPixelBufferUnlockBaseAddress(pb, .readOnly)
            if let blob {
                let point = CGPoint(x: bounds.minX + blob.centroid.x / sx, y: bounds.minY + blob.centroid.y / sy)
                if let stale, stale.contains(point) { staleFrames += 1; continue }
                return (point, perfNowNs())
            }
        }
        return nil
    }
}

/// Distinctive two-tone block for template matching (dark body, light bars).
final class PatternTargetView: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor(srgbRed: 0.15, green: 0.15, blue: 0.2, alpha: 1).setFill()
        bounds.fill()
        NSColor(srgbRed: 0.95, green: 0.85, blue: 0.2, alpha: 1).setFill()
        NSRect(x: 8, y: 8, width: bounds.width * 0.45, height: 8).fill()
        NSRect(x: bounds.width * 0.55, y: bounds.height - 16, width: bounds.width * 0.4, height: 8).fill()
        NSColor(srgbRed: 0.2, green: 0.8, blue: 0.9, alpha: 1).setFill()
        NSRect(x: bounds.width * 0.4, y: bounds.height * 0.35, width: 14, height: bounds.height * 0.3).fill()
    }
}

/// Plain text label (no control behaviour, so clicks reach the canvas).
final class TextTargetView: NSView {
    let text: String
    init(frame: NSRect, text: String) {
        self.text = text
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 28), .foregroundColor: NSColor.white]
        (text as NSString).draw(at: CGPoint(x: 6, y: 4), withAttributes: attrs)
    }
}

/// Real NSButton that reports its mouseDown time before normal handling (ax_appear arena).
final class BenchButton: NSButton {
    var onMouseDown: ((CGPoint, UInt64) -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        let ns = perfNowNs()
        let cocoa = window?.convertPoint(toScreen: event.locationInWindow) ?? .zero
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? 0
        onMouseDown?(CGPoint(x: cocoa.x, y: primaryMaxY - cocoa.y), ns)
        super.mouseDown(with: event)
    }
}

final class BenchCanvas: NSView {
    var onMouseDown: ((CGPoint, UInt64) -> Void)?
    var onKeyDown: ((UInt64) -> Void)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let ns = perfNowNs()
        let cocoa = window?.convertPoint(toScreen: event.locationInWindow) ?? .zero
        let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? 0
        onMouseDown?(CGPoint(x: cocoa.x, y: primaryMaxY - cocoa.y), ns)
    }

    override func keyDown(with event: NSEvent) { onKeyDown?(perfNowNs()) }
}

// MARK: - Loopback WebSocket (IPC cost without the daemon)

final class LoopbackWebSocket: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.opendive.perfbench.ws", qos: .userInteractive)
    private var connections: [NWConnection] = []

    init() throws {
        let parameters = NWParameters.tcp
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 16 << 20
        parameters.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.connections.append(connection)
            connection.start(queue: self.queue)
            self.receive(connection)
        }
    }

    func ready() async -> UInt16? {
        await withCheckedContinuation { (continuation: CheckedContinuation<UInt16?, Never>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            listener.stateUpdateHandler = { [weak self] state in
                let port: UInt16?
                switch state {
                case .ready: port = self?.listener.port?.rawValue
                case .failed, .cancelled: port = nil
                default: return
                }
                let first = resumed.withLock { done in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(returning: port) }
            }
            listener.start(queue: queue)
        }
    }

    private func receive(_ connection: NWConnection) {
        connection.receiveMessage { [weak self] _, _, _, error in
            guard error == nil else { return }
            let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
            let context = NWConnection.ContentContext(identifier: "ack", metadata: [metadata])
            connection.send(content: Data("k".utf8), contentContext: context, isComplete: true, completion: .idempotent)
            self?.receive(connection)
        }
    }

    func stop() {
        connections.forEach { $0.cancel() }
        listener.cancel()
    }
}
