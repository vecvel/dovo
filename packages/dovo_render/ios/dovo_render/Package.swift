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
        .package(name: "DovoEngine", path: "DovoEngine"),
    ],
    targets: [
        // The Flutter glue of the render API; the render layer is DovoEngine code.
        .target(
            name: "dovo_render",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework"),
                .product(name: "DovoEngine", package: "DovoEngine"),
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
