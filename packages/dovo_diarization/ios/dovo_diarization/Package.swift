// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "dovo_diarization",
    platforms: [
        .iOS("15.0")
    ],
    products: [
        .library(name: "dovo-diarization", targets: ["dovo_diarization"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "dovo_diarization",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework")
            ],
            resources: [
                .process("Resources/PrivacyInfo.xcprivacy")
            ]
        )
    ]
)
