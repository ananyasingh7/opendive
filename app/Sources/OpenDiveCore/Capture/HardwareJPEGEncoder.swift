// ABOUTME: VideoToolbox JPEG encoder (kCMVideoCodecType_JPEG, Apple media engine when available) for ScaledBitmaps,
// ABOUTME: with one cached compression session per size. Benchmarked against vImage + ImageIO before being used.

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Measured (Phase 3, M4 Max): VideoToolbox's JPEG `Quality` is effectively two-level (<0.60 → ~70 % of ImageIO q65
/// bytes; ≥0.60 → ImageIO-q65-equivalent regardless of the value). It is used only where it matches the requested
/// quality: q63–67, ~0.1–0.7 ms faster at ±1 % bytes. Everything else stays on ImageIO so `quality` is honoured.
public enum JPEGEncoderChoice {
    public static func prefersVideoToolbox(quality: Int) -> Bool { (63...67).contains(quality) }
}

public final class HardwareJPEGEncoder: @unchecked Sendable {
    public static let shared = HardwareJPEGEncoder()

    private let lock = NSLock()
    /// Keyed by `width << 32 | height` (no per-frame String building).
    private var sessions: [Int: VTCompressionSession] = [:]
    private var sessionQuality: [Int: Int] = [:]
    private static let pixelBufferAttributes = [kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()] as CFDictionary
    /// Whether the last created session reported hardware acceleration.
    public private(set) var lastSessionIsHardware: Bool?

    deinit {
        for session in sessions.values { VTCompressionSessionInvalidate(session) }
    }

    private func session(width: Int, height: Int) -> VTCompressionSession? {
        let key = width << 32 | height
        if let cached = sessions[key] { return cached }
        var session: VTCompressionSession?
        let spec: [CFString: Any] = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true]
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: kCMVideoCodecType_JPEG, encoderSpecification: spec as CFDictionary,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil,
                                                refcon: nil, compressionSessionOut: &session)
        guard status == noErr, let session else { return nil }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        var hardware: CFTypeRef?
        if withUnsafeMutablePointer(to: &hardware, { pointer in
            VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder, allocator: nil,
                                  valueOut: UnsafeMutableRawPointer(pointer))
        }) == noErr {
            lastSessionIsHardware = (hardware as? NSNumber)?.boolValue
        }
        sessions[key] = session
        return session
    }

    /// Encodes `bitmap` (BGRX) as a baseline JPEG at `quality` 1…100. Nil on any VideoToolbox failure.
    public func encode(_ bitmap: ScaledBitmap, quality: Int) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard let session = session(width: bitmap.width, height: bitmap.height) else { return nil }
        let key = bitmap.width << 32 | bitmap.height, q = min(max(quality, 1), 100)
        if sessionQuality[key] != q { // property set (and its NSNumber) only when the quality changes
            VTSessionSetProperty(session, key: kVTCompressionPropertyKey_Quality, value: NSNumber(value: Double(q) / 100))
            sessionQuality[key] = q
        }
        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferCreateWithBytes(nil, bitmap.width, bitmap.height, kCVPixelFormatType_32BGRA, bitmap.data, bitmap.rowBytes,
                                           nil, nil, Self.pixelBufferAttributes, &pixelBuffer) == kCVReturnSuccess,
              let pixelBuffer else { return nil }
        var output: Data?
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pixelBuffer, presentationTimeStamp: .zero, duration: .invalid,
                                                     frameProperties: nil, infoFlagsOut: nil) { status, _, sample in
            guard status == noErr, let sample, let block = CMSampleBufferGetDataBuffer(sample) else { return }
            var length = 0
            var pointer: UnsafeMutablePointer<CChar>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length,
                                              dataPointerOut: &pointer) == kCMBlockBufferNoErr, let pointer else { return }
            output = Data(bytes: pointer, count: length)
        }
        guard status == noErr else { return nil }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        return withExtendedLifetime(bitmap) { output }
    }
}
