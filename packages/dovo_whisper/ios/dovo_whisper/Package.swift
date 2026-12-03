// swift-tools-version: 5.9
import Foundation
import PackageDescription

private let whisperBinary = "Frameworks/WhisperCore.xcframework"
private let hasWhisperCore = FileManager.default.fileExists(
    atPath: URL(fileURLWithPath: #file)
        .deletingLastPathComponent()
        .appendingPathComponent(whisperBinary)
        .appendingPathComponent("Info.plist")
        .path
)

let package = Package(
    name: "dovo_whisper",
    platforms: [
        .iOS("15.0")
    ],
    products: [
        .library(name: "dovo-whisper", targets: ["dovo_whisper"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "dovo_whisper_shim",
            dependencies: hasWhisperCore ? ["WhisperCore"] : [],
            exclude: [
                "deps",
            ],
            publicHeadersPath: "include",
            cxxSettings: [
                .headerSearchPath("deps/src"),
                .headerSearchPath("deps/whisper_include"),
                .headerSearchPath("deps/ggml_include"),
                .define("DV_IOS", to: "1"),
            ],
            linkerSettings: [
                .linkedLibrary("c++"),
                .linkedFramework("Foundation"),
                .linkedFramework("Metal"),
            ]
        ),
        .target(
            name: "dovo_whisper",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework"),
                "dovo_whisper_shim",
            ],
            resources: [
                .process("Resources/PrivacyInfo.xcprivacy")
            ],
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("Metal"),
                .linkedFramework("UIKit"),
            ]
        ),
    ] + (hasWhisperCore ? [.binaryTarget(name: "WhisperCore", path: whisperBinary)] : []),
    cxxLanguageStandard: .cxx17
)
