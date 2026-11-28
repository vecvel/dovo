// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "dovo_face_tracking",
    platforms: [
        .iOS("15.0")
    ],
    products: [
        .library(name: "dovo-face-tracking", targets: ["dovo_face_tracking"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "dovo_face_tracking",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework")
            ]
        )
    ]
)
