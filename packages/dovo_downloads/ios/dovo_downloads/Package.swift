// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "dovo_downloads",
    platforms: [
        .iOS("15.0")
    ],
    products: [
        .library(name: "dovo-downloads", targets: ["dovo_downloads"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "dovo_downloads",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework")
            ],
            resources: [
                .process("Resources/PrivacyInfo.xcprivacy")
            ],
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("Network"),
            ]
        )
    ]
)
