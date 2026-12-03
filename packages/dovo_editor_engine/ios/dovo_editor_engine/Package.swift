// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "dovo_editor_engine",
    platforms: [
        .iOS("15.0")
    ],
    products: [
        .library(name: "dovo-editor-engine", targets: ["dovo_editor_engine"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "dovo_editor_engine",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework")
            ],
            resources: [
                .process("Resources/PrivacyInfo.xcprivacy"),
                .copy("Prebuilt"),
            ],
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("BackgroundTasks"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("MediaToolbox"),
                .linkedFramework("Metal"),
                .linkedFramework("VideoToolbox"),
            ]
        )
    ]
)
