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
        // The kernels' headers only: their code is compiled into DovoCore.
        .systemLibrary(name: "DovoMediaEngineKernels", path: "kernels/swiftpm"),
        .target(
            name: "DovoMediaEngine",
            dependencies: [
                "DovoMediaEngineKernels",
                "DovoCore",
            ] + (hasDav1d ? ["Dav1d"] : []),
            path: "apple",
            // apple/Render/ is the render layer: it builds in the dovo_render plugin's module while it
            // still speaks the plugin's Pigeon messages and Flutter's texture and messenger types.
            exclude: ["Render"],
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
