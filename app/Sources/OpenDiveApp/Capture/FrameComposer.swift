// ABOUTME: In-memory frame pipeline: one-pass vImage crop+scale (`prepare`), redaction fills + cached labels, ImageIO JPEG
// ABOUTME: (`finish`). The Phase 1 CoreImage/CGContext path is kept as `composeLegacy` for the perf bench. Nothing touches disk.

import AppKit
import CoreImage
import CoreVideo
import ImageIO
import OpenDiveCore
import UniformTypeIdentifiers

struct EncodedFrame {
    let data: Data
    let mimeType: String
    let pixelSize: CGSize
}

/// Output codec. `.auto` = WebP when ImageIO can encode it, else JPEG (production default).
enum FrameCodec: String {
    case auto, jpeg, webp
}

enum FrameComposer {
    static let ciContext = CIContext(options: [.cacheIntermediates: false, .useSoftwareRenderer: false])
    private static let redactionFill = CGColor(srgbRed: 0x0D / 255, green: 0x0E / 255, blue: 0x11 / 255, alpha: 1)

    static let supportsWebP: Bool = {
        let types = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        return types.contains(UTType.webP.identifier)
    }()

    static func targetSize(source: CGSize, maxEdge: Int) -> CGSize {
        let longEdge = max(source.width, source.height)
        guard longEdge > CGFloat(maxEdge), longEdge > 0 else { return source }
        let scale = CGFloat(maxEdge) / longEdge
        return CGSize(width: (source.width * scale).rounded(), height: (source.height * scale).rounded())
    }

    // MARK: vImage path (production)

    /// A scaled, not yet encoded frame. Scaling (the expensive part) runs in parallel with the AX snapshot; redaction is
    /// painted onto this bitmap before anything is encoded, so unredacted pixels never leave as JPEG.
    struct Prepared: @unchecked Sendable {
        let bitmap: ScaledBitmap
        /// Quartz global rect shown by the bitmap.
        let region: CGRect
        var size: CGSize { bitmap.size }
    }

    /// Crops `region` (Quartz global; must lie inside `frame.coveredRect`) and scales it to `maxEdge` in one vImage pass.
    static func prepare(frame: CapturedFrame, region: CGRect, maxEdge: Int) -> Prepared? {
        let covered = frame.coveredRect
        let visible = region.intersection(covered)
        guard !visible.isNull, visible.width >= 1, visible.height >= 1 else { return nil }
        let buffer = frame.pixelBuffer
        let crop = CaptureViewport.pixelCrop(region: visible, display: covered, pixelSize: frame.pixelSize)
        guard crop.width >= 1, crop.height >= 1 else { return nil }
        let size = VImageComposer.targetSize(source: crop.size, maxEdge: maxEdge)
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let view = BGRAView(base: base, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
                            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer))
        guard let bitmap = VImageComposer.scale(view, crop: crop, to: size) else { return nil }
        return Prepared(bitmap: bitmap, region: visible)
    }

    /// Paints redaction blocks (+ labels) and encodes JPEG.
    static func finish(_ prepared: Prepared, regions: [RedactionRegion], quality: Int) -> EncodedFrame? {
        if !regions.isEmpty {
            prepared.bitmap.fill(regions.map(\.pixelRect), bgra: (b: 0x11, g: 0x0E, r: 0x0D))
            let labels: [(image: CGImage, rect: CGRect)] = regions.compactMap { region in
                let r = region.pixelRect
                guard r.width > 120, r.height > 24, let image = labelImage(for: region.reason) else { return nil }
                let w = CGFloat(image.width), h = CGFloat(image.height)
                return (image, CGRect(x: (r.midX - w / 2).rounded(), y: (r.midY - h / 2).rounded(), width: w, height: h))
            }
            prepared.bitmap.draw(labels)
        }
        let hardware = JPEGEncoderChoice.prefersVideoToolbox(quality: quality) && useHardwareJPEG
            ? HardwareJPEGEncoder.shared.encode(prepared.bitmap, quality: quality) : nil
        guard let data = hardware ?? prepared.bitmap.jpeg(quality: quality) else { return nil }
        return EncodedFrame(data: data, mimeType: "image/jpeg", pixelSize: prepared.size)
    }

    /// VideoToolbox JPEG for q63–67 (see JPEGEncoderChoice); the bench flips it to compare.
    nonisolated(unsafe) static var useHardwareJPEG = true

    private static let labelLock = NSLock()
    private static var labelCache: [String: CGImage] = [:]

    /// Label bitmap rendered once per distinct text.
    static func labelImage(for reason: String) -> CGImage? {
        let text = reason.hasPrefix("sensitive_app:")
            ? "[REDACTED: \(reason.dropFirst("sensitive_app:".count)) — Sensitive App]"
            : "[SECURE_FIELD]"
        if let cached = labelLock.withLock({ labelCache[text] }) { return cached }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor(white: 0.63, alpha: 1),
        ]
        let string = NSAttributedString(string: text, attributes: attrs)
        let size = string.size()
        let width = Int(size.width.rounded(.up)) + 2, height = Int(size.height.rounded(.up)) + 2
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.setFillColor(redactionFill)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        string.draw(at: CGPoint(x: 1, y: 1))
        NSGraphicsContext.restoreGraphicsState()
        let image = ctx.makeImage()
        if let image { labelLock.withLock { labelCache[text] = image } }
        return image
    }

    // MARK: Legacy path (Phase 1 baseline; perf bench only)

    /// - Parameters:
    ///   - region: Quartz global rect to keep (the capture viewport); `display` is the captured display's bounds.
    ///   - planRegions: Called with the final pixel size so redaction rects are computed in output space.
    static func composeLegacy(
        pixelBuffer: CVPixelBuffer,
        region: CGRect,
        display: CGRect,
        maxEdge: Int,
        quality: Int,
        codec: FrameCodec = .auto,
        planRegions: (CGSize) -> [RedactionRegion]
    ) -> (EncodedFrame, [RedactionRegion])? {
        let source = CIImage(cvPixelBuffer: pixelBuffer)
        let crop = CaptureViewport.pixelCrop(region: region, display: display, pixelSize: source.extent.size)
        guard crop.width >= 1, crop.height >= 1 else { return nil }
        // CIImage space is bottom-left origin; the crop is top-left.
        let ciCrop = CaptureViewport.bottomLeftCrop(crop, pixelHeight: source.extent.height)
        guard let cgSource = ciContext.createCGImage(source, from: ciCrop) else { return nil }
        let size = targetSize(source: crop.size, maxEdge: maxEdge)
        let width = Int(size.width), height = Int(size.height)

        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cgSource, in: CGRect(x: 0, y: 0, width: width, height: height))

        let regions = planRegions(size)
        paint(regions: regions, into: ctx, height: CGFloat(height))

        guard let output = ctx.makeImage(), let encoded = encode(output, quality: quality, codec: codec) else { return nil }
        return (EncodedFrame(data: encoded.data, mimeType: encoded.mime, pixelSize: size), regions)
    }

    /// Paints solid redaction blocks with a short label. Region rects are top-left-origin pixels.
    private static func paint(regions: [RedactionRegion], into ctx: CGContext, height: CGFloat) {
        guard !regions.isEmpty else { return }
        let graphics = NSGraphicsContext(cgContext: ctx, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        for region in regions {
            let r = region.pixelRect
            let flipped = CGRect(x: r.minX, y: height - r.maxY, width: r.width, height: r.height)
            ctx.setFillColor(redactionFill)
            ctx.fill(flipped)
            guard flipped.width > 120, flipped.height > 24 else { continue }
            let label = region.reason.hasPrefix("sensitive_app:")
                ? "[REDACTED: \(region.reason.dropFirst("sensitive_app:".count)) — Sensitive App]"
                : "[SECURE_FIELD]"
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor(white: 0.63, alpha: 1),
            ]
            let text = NSAttributedString(string: label, attributes: attrs)
            let textSize = text.size()
            let origin = CGPoint(x: flipped.midX - textSize.width / 2, y: flipped.midY - textSize.height / 2)
            text.draw(at: origin)
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    static func encode(_ image: CGImage, quality: Int, codec: FrameCodec = .auto) -> (data: Data, mime: String)? {
        let useWebP = codec == .webp || (codec == .auto && supportsWebP)
        let type: UTType = useWebP ? .webP : .jpeg
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        let q = Double(min(max(quality, 1), 100)) / 100
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: q] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (data as Data, useWebP ? "image/webp" : "image/jpeg")
    }
}

/// Snapshot of on-screen windows (Quartz global bounds) used for sensitive-app blackout.
enum WindowInventory {
    /// Front-to-back stack with pid / layer / alpha for the pre-click occlusion guard (R3). Includes OpenDive's own
    /// windows (the guard ignores them by pid). Same single CGWindowList walk as `onScreenWindows`.
    static func stack() -> WindowStackSnapshot {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let capturedAt = MachClock.nowNs()
        var bundleByPID: [pid_t: String] = [:]
        let windows: [StackWindow] = list.compactMap { info in
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict) else { return nil }
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            guard layer < 1000 else { return nil }
            if bundleByPID[pid] == nil {
                bundleByPID[pid] = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
            }
            return StackWindow(pid: pid, bundleId: bundleByPID[pid].flatMap { $0.isEmpty ? nil : $0 },
                               ownerName: info[kCGWindowOwnerName as String] as? String ?? "?", bounds: bounds, layer: layer,
                               alpha: info[kCGWindowAlpha as String] as? Double ?? 1)
        }
        return WindowStackSnapshot(windows: windows, capturedAtNs: capturedAt)
    }

    static func onScreenWindows() -> [WindowSnapshot] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var bundleByPID: [pid_t: String] = [:]
        return list.compactMap { info in
            guard let owner = info[kCGWindowOwnerName as String] as? String,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  (info[kCGWindowLayer as String] as? Int ?? 0) < 1000 else { return nil }
            if bundleByPID[pid] == nil {
                bundleByPID[pid] = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
            }
            let bundle = bundleByPID[pid].flatMap { $0.isEmpty ? nil : $0 }
            return WindowSnapshot(ownerName: owner, bundleId: bundle, bounds: bounds)
        }
    }
}
