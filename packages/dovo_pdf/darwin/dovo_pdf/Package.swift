// swift-tools-version: 5.9
// OWNER: HOM-24
import PackageDescription

let package = Package(
    name: "dovo_pdf",
    platforms: [
        .iOS("15.0"),
        .macOS("10.15"),
    ],
    products: [
        .library(name: "dovo-pdf", targets: ["dovo_pdf"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "dovo_pdf",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework")
            ],
            resources: [
                .process("Resources/PrivacyInfo.xcprivacy")
            ],
            linkerSettings: [
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ImageIO"),
                .linkedFramework("PDFKit"),
                .linkedFramework("UIKit", .when(platforms: [.iOS])),
                .linkedFramework("Cocoa", .when(platforms: [.macOS])),
            ]
        )
    ]
)
