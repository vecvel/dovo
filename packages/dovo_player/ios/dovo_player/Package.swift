// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "dovo_player",
    platforms: [
        .iOS("15.0")
    ],
    products: [
        .library(name: "dovo-player", targets: ["dovo_player"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework"),
        .package(name: "DovoMediaEngine", path: "DovoMediaEngine"),
    ],
    targets: [
        .target(
            name: "dovo_player",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework"),
                .product(name: "DovoMediaEngine", package: "DovoMediaEngine"),
            ],
            resources: [
                .process("Resources/PrivacyInfo.xcprivacy")
            ],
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
