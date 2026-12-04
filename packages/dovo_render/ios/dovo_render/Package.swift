// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "dovo_render",
    platforms: [
        .iOS("15.0")
    ],
    products: [
        .library(name: "dovo-render", targets: ["dovo_render"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework"),
        .package(name: "DovoMediaEngine", path: "DovoMediaEngine"),
    ],
    targets: [
        // The Flutter glue of the render API; the render layer is DovoMediaEngine code.
        .target(
            name: "dovo_render",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework"),
                .product(name: "DovoMediaEngine", package: "DovoMediaEngine"),
            ],
            resources: [
                .process("Resources/PrivacyInfo.xcprivacy")
            ],
            linkerSettings: [
                .linkedFramework("UIKit")
            ]
        )
    ]
)
