// swift-tools-version: 5.9
// OWNER: HOM-11
import PackageDescription

let package = Package(
    name: "dovo_library",
    platforms: [
        .iOS("15.0"),
        .macOS("10.15"),
    ],
    products: [
        .library(name: "dovo-library", targets: ["dovo_library"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "dovo_library",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework")
            ],
            resources: [
                .process("Resources/PrivacyInfo.xcprivacy")
            ],
            // Glue and UI code, nothing per frame or per sample: built for size in release.
            swiftSettings: [.unsafeFlags(["-Osize"], .when(configuration: .release))],
            linkerSettings: [
                .linkedFramework("ImageIO"),
                .linkedFramework("PDFKit"),
                .linkedFramework("Photos"),
                .linkedFramework("Vision"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("PhotosUI", .when(platforms: [.iOS])),
                .linkedFramework("Network", .when(platforms: [.iOS])),
                .linkedFramework("UIKit", .when(platforms: [.iOS])),
                .linkedFramework("VisionKit", .when(platforms: [.iOS])),
                .linkedFramework("Cocoa", .when(platforms: [.macOS])),
            ]
        )
    ]
)
