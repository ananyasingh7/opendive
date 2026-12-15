// ABOUTME: Offline (no screen, no input) Phase 3 benchmarks on a synthetic UI-like 2589×1440 frame: VideoToolbox vs
// ABOUTME: ImageIO JPEG, and reactive detector costs. Prints `PERF|…` rows; run with `swift test -c release`.

import CoreGraphics
import CoreText
import ImageIO
import Vision
import XCTest
@testable import OpenDiveCore

final class Phase3PerfTests: XCTestCase {
    /// Dense, text-heavy BGRA frame (panels, buttons, 60 lines of text) similar to a real app window.
    static let frame: (bytes: [UInt8], width: Int, height: Int, bpr: Int) = {
        let w = 2589, h = 1440, bpr = w * 4
        var bytes = [UInt8](repeating: 0, count: bpr * h)
        bytes.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.96, blue: 0.97, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.setFillColor(CGColor(srgbRed: 0.88, green: 0.9, blue: 0.93, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: 420, height: h))
            for i in 0..<12 {
                ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.45, blue: 0.95, alpha: 1))
                ctx.fill(CGRect(x: 500 + i * 160, y: 60, width: 130, height: 36))
            }
            let font = CTFontCreateWithName("Menlo" as CFString, 22, nil)
            for line in 0..<60 {
                let text = "Line \(line): the quick brown fox jumps over the lazy dog 0123456789 — Meeting at 12:30, Room 4B"
                let attr = NSAttributedString(string: text, attributes: [kCTFontAttributeName as NSAttributedString.Key: font,
                                                                         kCTForegroundColorAttributeName as NSAttributedString.Key:
                                                                             CGColor(srgbRed: 0.1, green: 0.1, blue: 0.12, alpha: 1)])
                ctx.textPosition = CGPoint(x: 460, y: CGFloat(h - 140 - line * 21))
                CTLineDraw(CTLineCreateWithAttributedString(attr), ctx)
            }
            // A distinctive "Continue" button for template/text matching.
            ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.6, blue: 0.3, alpha: 1))
            ctx.fill(CGRect(x: 1900, y: 300, width: 220, height: 60))
            let label = NSAttributedString(string: "Continue", attributes: [kCTFontAttributeName as NSAttributedString.Key:
                                                                                CTFontCreateWithName("Helvetica-Bold" as CFString, 30, nil),
                                                                            kCTForegroundColorAttributeName as NSAttributedString.Key:
                                                                                CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)])
            ctx.textPosition = CGPoint(x: 1945, y: 318)
            CTLineDraw(CTLineCreateWithAttributedString(label), ctx)
        }
        return (bytes, w, h, bpr)
    }()

    private func time(_ n: Int, _ body: () -> Void) -> PerfStats {
        var samples: [Double] = []
        for _ in 0..<n {
            let t0 = MachClock.nowNs()
            body()
            samples.append(MachClock.ms(from: t0, to: MachClock.nowNs()))
        }
        return PerfStats(samples)
    }

    private func row(_ name: String, _ stats: PerfStats, _ note: String = "") {
        print(String(format: "PERF|%@|p50=%.2f|p95=%.2f|%@", name, stats.p50, stats.p95, note))
    }

    func testVideoToolboxVersusImageIOJPEG() throws {
        let f = Self.frame
        for (edge, quality) in [(1024, 65), (896, 60), (768, 65)] {
            let size = VImageComposer.targetSize(source: CGSize(width: f.width, height: f.height), maxEdge: edge)
            let bitmap = try XCTUnwrap(f.bytes.withUnsafeBytes {
                VImageComposer.scale(BGRAView(base: $0.baseAddress!, width: f.width, height: f.height, bytesPerRow: f.bpr),
                                     crop: CGRect(x: 0, y: 0, width: f.width, height: f.height), to: size)
            })
            var ioBytes = 0, vtBytes = 0
            let io = time(40) { ioBytes = bitmap.jpeg(quality: quality)?.count ?? 0 }
            _ = HardwareJPEGEncoder.shared.encode(bitmap, quality: quality) // warm the session
            let vt = time(40) { vtBytes = HardwareJPEGEncoder.shared.encode(bitmap, quality: quality)?.count ?? 0 }
            row("jpeg_imageio_\(edge)_q\(quality)", io, "\(ioBytes) bytes")
            row("jpeg_videotoolbox_\(edge)_q\(quality)", vt,
                "\(vtBytes) bytes hw=\(HardwareJPEGEncoder.shared.lastSessionIsHardware.map(String.init) ?? "?")")
            // VT output must be a decodable JPEG of the right size.
            if let data = HardwareJPEGEncoder.shared.encode(bitmap, quality: quality) {
                let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
                XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.jpeg")
                let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
                XCTAssertEqual(props?[kCGImagePropertyPixelWidth] as? Int, bitmap.width)
                XCTAssertEqual(props?[kCGImagePropertyPixelHeight] as? Int, bitmap.height)
            }
            XCTAssertGreaterThan(ioBytes, 0)
        }
    }

    func testDetectorCosts() throws {
        let f = Self.frame
        try f.bytes.withUnsafeBytes { raw in
            let view = BGRAView(base: raw.baseAddress!, width: f.width, height: f.height, bytesPerRow: f.bpr)
            let full = view.bounds
            // The synthetic frame is drawn bottom-left; buffer rows are top-down, so the button sits at y = 1440-360.
            let button = CGRect(x: 1900, y: 1440 - 360, width: 220, height: 60)

            let color = time(30) { _ = ColorBlobDetector.detect(view, roi: full, rgb: [31, 153, 77], tolerance: 24, minArea: 50, maxArea: 1_000_000) }
            row("color_blob_full_viewport", color)
            let hit = ColorBlobDetector.detect(view, roi: full, rgb: [31, 153, 77], tolerance: 24, minArea: 50, maxArea: 1_000_000)
            XCTAssertEqual(hit?.point.x ?? 0, button.midX, accuracy: 20)

            var grid: LumaGrid?
            let gridTime = time(30) { grid = LumaGrid(view, roi: full, stride: 3) }
            row("diff_reference_grid_full_viewport", gridTime)
            let reference = try XCTUnwrap(grid)
            let diff = time(30) { _ = DiffCentroidDetector.detect(view, reference: reference, threshold: 28, minArea: 16, maxArea: .max) }
            row("diff_centroid_full_viewport (no change)", diff)

            let template = try XCTUnwrap(TemplateMatcher(view, rect: button))
            var found: Detection?
            let tm = time(20) { found = template.detect(view, roi: full, maxMeanDiff: 24) }
            row("template_match_full_viewport", tm, "factor \(template.factor) → \(template.width)x\(template.height)")
            XCTAssertEqual(found?.point.x ?? 0, button.midX, accuracy: Double(template.factor) + 1)
            XCTAssertEqual(found?.point.y ?? 0, button.midY, accuracy: Double(template.factor) + 1)
            let half = CGRect(x: 1294, y: 0, width: 1295, height: 1440)
            let tmHalf = time(20) { _ = template.detect(view, roi: half, maxMeanDiff: 24) }
            row("template_match_half_viewport", tmHalf)

            // text_match: Vision .fast on a 1280×720 ROI around the button (as the engine crops it).
            let roi = CGRect(x: 1300, y: 700, width: 1280, height: 720)
            let bitmap = try XCTUnwrap(VImageComposer.scale(view, crop: roi, to: roi.size))
            let image = try XCTUnwrap(bitmap.cgImage())
            var matched = false
            let vision = time(10) {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .fast
                request.usesLanguageCorrection = false
                try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
                matched = (request.results ?? []).contains { $0.topCandidates(1).first?.string.lowercased().contains("continue") == true }
            }
            row("text_match_vision_fast_1280x720", vision, "found=\(matched)")
            XCTAssertTrue(matched)
        }
    }
}

final class Phase3QualitySweep: XCTestCase {
    func testVTQualityCurve() throws {
        let f = Phase3PerfTests.frame
        for edge in [1024, 896, 768] {
            let size = VImageComposer.targetSize(source: CGSize(width: f.width, height: f.height), maxEdge: edge)
            let bitmap = try XCTUnwrap(f.bytes.withUnsafeBytes {
                VImageComposer.scale(BGRAView(base: $0.baseAddress!, width: f.width, height: f.height, bytesPerRow: f.bpr),
                                     crop: CGRect(x: 0, y: 0, width: f.width, height: f.height), to: size)
            })
            var line = "SWEEP|\(edge)"
            for q in stride(from: 50, through: 80, by: 5) {
                let io = bitmap.jpeg(quality: q)?.count ?? 0
                let vt = HardwareJPEGEncoder.shared.encode(bitmap, quality: q)?.count ?? 0
                line += "|q\(q) io=\(io) vt=\(vt)"
            }
            print(line)
        }
    }
}
