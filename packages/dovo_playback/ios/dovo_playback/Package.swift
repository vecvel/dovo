// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "dovo_playback",
    platforms: [
        .iOS("15.0")
    ],
    products: [
        .library(name: "dovo-playback", targets: ["dovo_playback"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework"),
        .package(name: "DovoMediaEngine", path: "DovoMediaEngine"),
    ],
    targets: [
        .target(
            name: "dovo_playback",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework"),
                .product(name: "DovoMediaEngine", package: "DovoMediaEngine"),
            ],
            resources: [
                .process("Resources/PrivacyInfo.xcprivacy")
            ],
            // Glue and UI code, nothing per frame or per sample: built for size in release.
            swiftSettings: [.unsafeFlags(["-Osize"], .when(configuration: .release))],
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("AVKit"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("MediaPlayer"),
                .linkedFramework("Network"),
                .linkedFramework("VideoToolbox"),
            ]
        )
    ]
)
