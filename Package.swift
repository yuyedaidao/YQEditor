// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "YQEditor",
    defaultLocalization: "zh-Hans",
    platforms: [
        .iOS(.v18)
    ],
    products: [
        .library(name: "YQEditor", targets: ["YQEditor"])
    ],
    targets: [
        .target(
            name: "YQEditor",
            resources: [
                .process("Resources")
            ]
        ),
        .testTarget(name: "YQEditorTests", dependencies: ["YQEditor"])
    ]
)
