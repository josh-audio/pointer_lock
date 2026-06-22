// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "pointer_lock",
    platforms: [
        .macOS("10.11")
    ],
    products: [
        .library(name: "pointer-lock", targets: ["pointer_lock"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework")
    ],
    targets: [
        .target(
            name: "pointer_lock",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework")
            ],
            resources: [
                // If this plugin starts collecting user data, update the privacy manifest
                // and uncomment the following line.
                // .process("PrivacyInfo.xcprivacy"),
            ]
        )
    ]
)
