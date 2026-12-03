// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "dovo_secure_keys",
    platforms: [
        .iOS("15.0")
    ],
    products: [
        .library(name: "dovo-secure-keys", targets: ["dovo_secure_keys"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "dovo_secure_keys",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework")
            ],
            resources: [
                .process("Resources/PrivacyInfo.xcprivacy")
            ],
            linkerSettings: [
                .linkedFramework("Security"),
            ]
        )
    ]
)
