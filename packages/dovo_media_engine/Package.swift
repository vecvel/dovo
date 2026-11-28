// swift-tools-version: 5.9
import Foundation
import PackageDescription

private let dav1dBinary = "Frameworks/Dav1d.xcframework"
private let hasDav1d = FileManager.default.fileExists(
    atPath: URL(fileURLWithPath: #file)
        .deletingLastPathComponent()
        .appendingPathComponent(dav1dBinary)
        .appendingPathComponent("Info.plist")
        .path
)

let package = Package(
    name: "DovoMediaEngine",
    platforms: [
        .iOS("15.0")
    ],
    products: [
        .library(name: "DovoMediaEngine", targets: ["DovoMediaEngine"])
    ],
    targets: [
        .target(
            name: "DovoMediaEngineKernels",
            path: "kernels",
            exclude: [
                "dovo_vp9_butterflies.inc",
                "dovo_vp9_butterflies16.inc",
            ],
            publicHeadersPath: "."
        ),
        .target(
            name: "DovoMediaEngine",
            dependencies: [
                "DovoMediaEngineKernels",
                "DovoCore",
            ] + (hasDav1d ? ["Dav1d"] : []),
            path: "apple",
            resources: [
                .process("Resources/PrivacyInfo.xcprivacy")
            ],
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("AVKit"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Network"),
                .linkedFramework("UIKit"),
                .linkedFramework("VideoToolbox"),
            ]
        ),
        .binaryTarget(name: "DovoCore", path: "Frameworks/DovoCore.xcframework"),
    ] + (hasDav1d ? [.binaryTarget(name: "Dav1d", path: dav1dBinary)] : [])
)
