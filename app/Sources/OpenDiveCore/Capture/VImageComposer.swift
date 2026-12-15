// ABOUTME: One-pass frame encoder: vImage crop+scale straight from a BGRA buffer into an owned bitmap, solid redaction
// ABOUTME: fills, optional label images, then ImageIO JPEG. Replaces CI→CGImage→CGContext (11 ms → ~3.5 ms measured).

import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Owned BGRX bitmap (top-left origin) produced by `VImageComposer.scale`. Its storage comes from (and returns to) a
/// `BufferPool`, so steady-state frames of the same size reuse memory instead of mmap + zero-fill each time. Pooled
/// storage holds stale pixels: whoever creates the bitmap must overwrite all of it.
public final class ScaledBitmap: @unchecked Sendable {
    public let width: Int
    public let height: Int
    public let rowBytes: Int
    public let data: UnsafeMutableRawPointer
    private let pool: BufferPool?

    init(width: Int, height: Int, pool: BufferPool? = .shared) {
        self.width = width
        self.height = height
        rowBytes = width * 4
        self.pool = pool
        let byteCount = rowBytes * height
        data = pool?.take(byteCount: byteCount) ?? UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: BufferPool.alignment)
    }

    deinit {
        if let pool { pool.give(data, byteCount: rowBytes * height) } else { data.deallocate() }
    }

    public var size: CGSize { CGSize(width: width, height: height) }

    /// Fills top-left-origin pixel rects with an opaque BGRA colour.
    public func fill(_ rects: [CGRect], bgra: (b: UInt8, g: UInt8, r: UInt8)) {
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        var color: [UInt8] = [bgra.b, bgra.g, bgra.r, 255]
        for rect in rects {
            let r = rect.integral.intersection(bounds)
            guard !r.isNull, r.width >= 1, r.height >= 1 else { continue }
            var sub = vImage_Buffer(data: data + Int(r.minY) * rowBytes + Int(r.minX) * 4, height: vImagePixelCount(r.height),
                                    width: vImagePixelCount(r.width), rowBytes: rowBytes)
            vImageBufferFill_ARGB8888(&sub, &color, vImage_Flags(kvImageNoFlags))
        }
    }

    /// Draws images (e.g. cached redaction labels) at top-left-origin pixel rects.
    public func draw(_ items: [(image: CGImage, rect: CGRect)]) {
        guard !items.isEmpty, let ctx = context() else { return }
        for item in items {
            let r = item.rect
            ctx.draw(item.image, in: CGRect(x: r.minX, y: CGFloat(height) - r.maxY, width: r.width, height: r.height))
        }
    }

    private func context() -> CGContext? {
        CGContext(data: data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: rowBytes,
                  space: VImageComposer.srgb, bitmapInfo: VImageComposer.bitmapInfo)
    }

    /// Zero-copy CGImage view of the bitmap. The bitmap must outlive the image.
    public func cgImage() -> CGImage? {
        guard let cfData = CFDataCreateWithBytesNoCopy(nil, data.assumingMemoryBound(to: UInt8.self), rowBytes * height, kCFAllocatorNull),
              let provider = CGDataProvider(data: cfData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes, space: VImageComposer.srgb,
                       bitmapInfo: CGBitmapInfo(rawValue: VImageComposer.bitmapInfo), provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }

    public func jpeg(quality: Int) -> Data? {
        guard let image = cgImage() else { return nil }
        let data = withExtendedLifetime(self) { VImageComposer.encodeJPEG(image, quality: quality) }
        return data
    }
}

public enum VImageComposer {
    static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    static let bitmapInfo = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    /// Long edge clamped to `maxEdge`, aspect preserved, never upscaled.
    public static func targetSize(source: CGSize, maxEdge: Int) -> CGSize {
        let longEdge = max(source.width, source.height)
        guard longEdge > CGFloat(maxEdge), longEdge > 0 else { return CGSize(width: source.width.rounded(), height: source.height.rounded()) }
        let scale = CGFloat(maxEdge) / longEdge
        return CGSize(width: max(1, (source.width * scale).rounded()), height: max(1, (source.height * scale).rounded()))
    }

    /// Crops `crop` (top-left-origin pixels, clipped to the buffer) and scales it to `size` in one vImage pass.
    /// Every destination pixel is written, which is what makes pooled (stale) storage safe to hand out.
    public static func scale(_ view: BGRAView, crop: CGRect, to size: CGSize, pool: BufferPool? = .shared) -> ScaledBitmap? {
        let c = crop.integral.intersection(view.bounds)
        guard !c.isNull, c.width >= 1, c.height >= 1, size.width >= 1, size.height >= 1 else { return nil }
        let out = ScaledBitmap(width: Int(size.width), height: Int(size.height), pool: pool)
        var src = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: view.base) + Int(c.minY) * view.bytesPerRow + Int(c.minX) * 4,
                                height: vImagePixelCount(c.height), width: vImagePixelCount(c.width), rowBytes: view.bytesPerRow)
        var dst = vImage_Buffer(data: out.data, height: vImagePixelCount(out.height), width: vImagePixelCount(out.width), rowBytes: out.rowBytes)
        let error: vImage_Error
        if Int(c.width) == out.width, Int(c.height) == out.height {
            error = vImageCopyBuffer(&src, &dst, 4, vImage_Flags(kvImageNoFlags))
        } else {
            // vImage would malloc + free its own temp buffer on every call; hand it a pooled one instead.
            let tempSize = vImageScale_ARGB8888(&src, &dst, nil, vImage_Flags(kvImageGetTempBufferSize))
            if tempSize > 0, let pool {
                let temp = pool.take(byteCount: tempSize)
                error = vImageScale_ARGB8888(&src, &dst, temp, vImage_Flags(kvImageNoFlags))
                pool.give(temp, byteCount: tempSize)
            } else {
                error = vImageScale_ARGB8888(&src, &dst, nil, vImage_Flags(kvImageNoFlags))
            }
        }
        return error == kvImageNoError ? out : nil
    }

    public static func encodeJPEG(_ image: CGImage, quality: Int) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        let q = Double(min(max(quality, 1), 100)) / 100
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: q] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}
