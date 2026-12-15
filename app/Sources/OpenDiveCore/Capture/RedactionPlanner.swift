// ABOUTME: Decides which screen regions to black out before a frame is encoded (SPEC §4.4).
// ABOUTME: Pure geometry: sensitive-app windows + AXSecureTextField rects → pixel rects + normalized contract regions.

import CoreGraphics
import Foundation

public struct WindowSnapshot: Equatable, Sendable {
    public var ownerName: String
    public var bundleId: String?
    /// Quartz global bounds.
    public var bounds: CGRect

    public init(ownerName: String, bundleId: String?, bounds: CGRect) {
        self.ownerName = ownerName
        self.bundleId = bundleId
        self.bounds = bounds
    }
}

public struct RedactionRegion: Equatable, Sendable {
    public var reason: String
    /// Rect in the encoded image's pixel space (top-left origin).
    public var pixelRect: CGRect
    /// Normalized contract bounds `[x1, y1, x2, y2]`.
    public var normalizedBounds: [Int]

    public init(reason: String, pixelRect: CGRect, normalizedBounds: [Int]) {
        self.reason = reason
        self.pixelRect = pixelRect
        self.normalizedBounds = normalizedBounds
    }

    public var contractInfo: RedactedRegionInfo {
        RedactedRegionInfo(reason: reason, bounds: normalizedBounds)
    }
}

public struct SensitiveAppBlocklist: Equatable, Sendable {
    public static let defaultNames = [
        "1Password", "Bitwarden", "Keychain Access", "Apple Passwords", "KeePassXC", "LastPass", "Dashlane",
    ]

    /// Process/owner names and bundle ids that macOS reports for the default blocklist entries.
    private static let aliases: [String: [String]] = [
        "1password": ["1password 7", "1password 8", "com.1password.1password", "com.agilebits.onepassword7"],
        "bitwarden": ["com.bitwarden.desktop"],
        "keychain access": ["com.apple.keychainaccess"],
        "apple passwords": ["passwords", "com.apple.passwords"],
        "keepassxc": ["org.keepassxc.keepassxc"],
        "lastpass": ["com.lastpass.lastpassmacdesktop"],
        "dashlane": ["com.dashlane.dashlanephonefinal", "com.dashlane.dashlane"],
    ]

    public var names: [String]

    public init(names: [String] = SensitiveAppBlocklist.defaultNames) {
        self.names = names
    }

    /// Returns the configured display name that matched, if the app is blocklisted.
    public func match(ownerName: String, bundleId: String?) -> String? {
        let owner = Self.normalize(ownerName)
        let bundle = bundleId.map(Self.normalize)
        for name in names {
            let key = Self.normalize(name)
            let candidates = Set([key] + (Self.aliases[key] ?? []))
            if candidates.contains(owner) { return name }
            if let bundle, candidates.contains(bundle) { return name }
            // "1Password 8" style owner names that start with a configured name.
            if !key.isEmpty, owner.hasPrefix(key + " ") { return name }
        }
        return nil
    }

    public func isBlocked(ownerName: String, bundleId: String?) -> Bool {
        match(ownerName: ownerName, bundleId: bundleId) != nil
    }

    private static func normalize(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

public enum RedactionPlanner {
    /// Extra pixels (in display points) added around secure fields so caret/edge glyphs never leak.
    public static let secureFieldPadding: CGFloat = 2

    /// - Parameters:
    ///   - displayBounds: Captured display in Quartz global points.
    ///   - imageSize: Encoded image size in pixels.
    ///   - windows: On-screen windows (any z-order); sensitive ones are blacked out in full.
    ///   - secureFieldRects: Quartz global rects of AXSecureTextField elements.
    public static func plan(
        displayBounds: CGRect,
        imageSize: CGSize,
        windows: [WindowSnapshot],
        secureFieldRects: [CGRect],
        blocklist: SensitiveAppBlocklist,
        maskSecureFields: Bool = true
    ) -> [RedactionRegion] {
        let mapper = CoordinateMapper(displayBounds: displayBounds)
        var regions: [RedactionRegion] = []

        for window in windows {
            guard let name = blocklist.match(ownerName: window.ownerName, bundleId: window.bundleId) else { continue }
            if let region = makeRegion(reason: "sensitive_app:\(name)", globalRect: window.bounds, mapper: mapper, imageSize: imageSize) {
                regions.append(region)
            }
        }

        if maskSecureFields {
            for rect in secureFieldRects {
                let padded = rect.insetBy(dx: -secureFieldPadding, dy: -secureFieldPadding)
                if let region = makeRegion(reason: "secure_field", globalRect: padded, mapper: mapper, imageSize: imageSize) {
                    regions.append(region)
                }
            }
        }
        return regions
    }

    /// Maps a global rect into image pixels, rounding outward so masking never under-covers.
    public static func pixelRect(globalRect: CGRect, displayBounds: CGRect, imageSize: CGSize) -> CGRect? {
        let clipped = globalRect.standardized.intersection(displayBounds)
        guard !clipped.isNull, clipped.width > 0, clipped.height > 0,
              displayBounds.width > 0, displayBounds.height > 0 else { return nil }
        let sx = imageSize.width / displayBounds.width
        let sy = imageSize.height / displayBounds.height
        let x1 = floor((clipped.minX - displayBounds.minX) * sx)
        let y1 = floor((clipped.minY - displayBounds.minY) * sy)
        let x2 = ceil((clipped.maxX - displayBounds.minX) * sx)
        let y2 = ceil((clipped.maxY - displayBounds.minY) * sy)
        let rect = CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1)
        return rect.intersection(CGRect(origin: .zero, size: imageSize))
    }

    private static func makeRegion(reason: String, globalRect: CGRect, mapper: CoordinateMapper, imageSize: CGSize) -> RedactionRegion? {
        guard let px = pixelRect(globalRect: globalRect, displayBounds: mapper.displayBounds, imageSize: imageSize),
              let norm = mapper.normalizedBounds(globalRect) else { return nil }
        return RedactionRegion(reason: reason, pixelRect: px, normalizedBounds: norm)
    }
}
