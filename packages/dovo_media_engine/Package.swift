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
            // The render layer's Core Image kernels ship prebuilt (Render/Compositor/Prebuilt/, copied
            // into the module bundle's Prebuilt/); their Metal source and build script are not part of
            // the build (Xcode 26 ships no Metal toolchain).
            exclude: ["Render/Compositor/Shaders"],
            resources: [
                .process("Resources/PrivacyInfo.xcprivacy"),
                .copy("Render/Compositor/Prebuilt"),
            ],
            // Kept at -O (speed): the per-frame and per-sample work around the core's decoders and
            // the render layer's compositor, preview and export run here, and built for size it
            // measured slower. Release builds skip the runtime exclusivity checks: the software
            // decoders' hot loops read and write class state from threads whose work never overlaps
            // by construction (debug builds keep the checks).
            swiftSettings: [.unsafeFlags(["-enforce-exclusivity=unchecked"], .when(configuration: .release))],
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AVKit"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("BackgroundTasks"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreText"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("ImageIO"),
                .linkedFramework("MediaToolbox"),
                .linkedFramework("Metal"),
                .linkedFramework("Network"),
                .linkedFramework("UIKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("Vision"),
            ]
        ),
        .binaryTarget(name: "DovoCore", path: "Frameworks/DovoCore.xcframework"),
    ] + (hasDav1d ? [.binaryTarget(name: "Dav1d", path: dav1dBinary)] : [])
)
