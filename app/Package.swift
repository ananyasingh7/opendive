// swift-tools-version:5.10
// ABOUTME: SwiftPM manifest for the native OpenDive macOS app.
// ABOUTME: OpenDiveCore holds pure, testable logic; OpenDiveApp holds the AppKit/SwiftUI surfaces.

import PackageDescription

let package = Package(
    name: "OpenDive",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "OpenDive", targets: ["OpenDiveApp"]),
        .library(name: "OpenDiveCore", targets: ["OpenDiveCore"]),
    ],
    targets: [
        .target(
            name: "OpenDiveCore",
            path: "Sources/OpenDiveCore"
        ),
        .executableTarget(
            name: "OpenDiveApp",
            dependencies: ["OpenDiveCore"],
            path: "Sources/OpenDiveApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("Security"),
                .linkedFramework("ImageIO"),
                .linkedFramework("CoreImage"),
                .linkedFramework("Vision"),
            ]
        ),
        .testTarget(
            name: "OpenDiveCoreTests",
            dependencies: ["OpenDiveCore"],
            path: "Tests/OpenDiveCoreTests"
        ),
    ]
)
