// ABOUTME: Tests sensitive-app and AXSecureTextField redaction rect planning (SPEC §4.4).
// ABOUTME: Verifies blocklist aliasing, pixel scaling, outward rounding, clipping, and normalized contract bounds.

import CoreGraphics
import XCTest
@testable import OpenDiveCore

final class RedactionPlannerTests: XCTestCase {
    let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let blocklist = SensitiveAppBlocklist()

    func testDefaultBlocklistMatchesAllSevenAppsAndAliases() {
        for name in SensitiveAppBlocklist.defaultNames {
            XCTAssertTrue(blocklist.isBlocked(ownerName: name, bundleId: nil), name)
        }
        XCTAssertEqual(blocklist.match(ownerName: "Passwords", bundleId: "com.apple.Passwords"), "Apple Passwords")
        XCTAssertEqual(blocklist.match(ownerName: "1Password 7", bundleId: nil), "1Password")
        XCTAssertEqual(blocklist.match(ownerName: "Whatever", bundleId: "com.bitwarden.desktop"), "Bitwarden")
        XCTAssertFalse(blocklist.isBlocked(ownerName: "Mail", bundleId: "com.apple.mail"))
        XCTAssertFalse(blocklist.isBlocked(ownerName: "1Passwordish", bundleId: nil))
    }

    func testCustomBlocklist() {
        let custom = SensitiveAppBlocklist(names: ["Chase Bank"])
        XCTAssertTrue(custom.isBlocked(ownerName: "chase bank", bundleId: nil))
        XCTAssertFalse(custom.isBlocked(ownerName: "1Password", bundleId: nil))
    }

    func testSensitiveWindowRedactedAtFullResolution() {
        let windows = [
            WindowSnapshot(ownerName: "Mail", bundleId: "com.apple.mail", bounds: CGRect(x: 500, y: 50, width: 500, height: 400)),
            WindowSnapshot(ownerName: "1Password", bundleId: nil, bounds: CGRect(x: 48, y: 392, width: 410, height: 224)),
        ]
        let regions = RedactionPlanner.plan(displayBounds: display, imageSize: CGSize(width: 2880, height: 1800),
                                            windows: windows, secureFieldRects: [], blocklist: blocklist)
        XCTAssertEqual(regions.count, 1)
        XCTAssertEqual(regions[0].reason, "sensitive_app:1Password")
        XCTAssertEqual(regions[0].pixelRect, CGRect(x: 96, y: 784, width: 820, height: 448))
        XCTAssertEqual(regions[0].normalizedBounds, [33, 436, 318, 684])
    }

    func testDownscaledImageRoundsOutward() throws {
        let rect = try XCTUnwrap(RedactionPlanner.pixelRect(globalRect: CGRect(x: 10.4, y: 10.4, width: 10.2, height: 10.2),
                                                            displayBounds: display, imageSize: CGSize(width: 1024, height: 640)))
        // 1024/1440 ≈ 0.711: [7.39 .. 14.65] → floor/ceil → [7 .. 15]
        XCTAssertEqual(rect, CGRect(x: 7, y: 7, width: 8, height: 8))
    }

    func testSecureFieldsArePaddedAndCanBeDisabled() {
        let field = CGRect(x: 100, y: 100, width: 200, height: 24)
        let regions = RedactionPlanner.plan(displayBounds: display, imageSize: display.size, windows: [],
                                            secureFieldRects: [field], blocklist: blocklist)
        XCTAssertEqual(regions.count, 1)
        XCTAssertEqual(regions[0].reason, "secure_field")
        XCTAssertEqual(regions[0].pixelRect, CGRect(x: 98, y: 98, width: 204, height: 28))

        let disabled = RedactionPlanner.plan(displayBounds: display, imageSize: display.size, windows: [],
                                             secureFieldRects: [field], blocklist: blocklist, maskSecureFields: false)
        XCTAssertTrue(disabled.isEmpty)
    }

    func testClipsToDisplayAndIgnoresOtherMonitors() {
        let secondary = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let windows = [
            WindowSnapshot(ownerName: "Bitwarden", bundleId: nil, bounds: CGRect(x: 1300, y: 800, width: 400, height: 300)),
            WindowSnapshot(ownerName: "KeePassXC", bundleId: nil, bounds: CGRect(x: 2000, y: 100, width: 300, height: 300)),
        ]
        let regions = RedactionPlanner.plan(displayBounds: display, imageSize: display.size, windows: windows,
                                            secureFieldRects: [], blocklist: blocklist)
        XCTAssertEqual(regions.count, 1)
        XCTAssertEqual(regions[0].pixelRect, CGRect(x: 1300, y: 800, width: 140, height: 100))
        XCTAssertEqual(regions[0].normalizedBounds, [903, 889, 1000, 1000])

        let onSecondary = RedactionPlanner.plan(displayBounds: secondary, imageSize: CGSize(width: 1920, height: 1080),
                                                windows: windows, secureFieldRects: [], blocklist: blocklist)
        XCTAssertEqual(onSecondary.map(\.reason), ["sensitive_app:Bitwarden", "sensitive_app:KeePassXC"])
        XCTAssertEqual(onSecondary[1].pixelRect, CGRect(x: 560, y: 100, width: 300, height: 300))
    }
}
