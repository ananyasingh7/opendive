// ABOUTME: In-memory frame pipeline: downscale to max edge, paint redaction rects onto pixels, encode WebP (or JPEG fallback).
// ABOUTME: Nothing touches disk; the input CVPixelBuffer and intermediate bitmaps are released after encoding.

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

enum FrameComposer {
    private static let ciContext = CIContext(options: [.cacheIntermediates: false, .useSoftwareRenderer: false])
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

    /// - Parameters:
    ///   - region: Quartz global rect to keep (the capture viewport); `display` is the captured display's bounds.
    ///   - planRegions: Called with the final pixel size so redaction rects are computed in output space.
    static func compose(
        pixelBuffer: CVPixelBuffer,
        region: CGRect,
        display: CGRect,
        maxEdge: Int,
        quality: Int,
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

        guard let output = ctx.makeImage(), let encoded = encode(output, quality: quality) else { return nil }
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

    private static func encode(_ image: CGImage, quality: Int) -> (data: Data, mime: String)? {
        let type: UTType = supportsWebP ? .webP : .jpeg
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        let q = Double(min(max(quality, 1), 100)) / 100
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: q] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (data as Data, supportsWebP ? "image/webp" : "image/jpeg")
    }
}

/// Snapshot of on-screen windows (Quartz global bounds) used for sensitive-app blackout.
enum WindowInventory {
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
