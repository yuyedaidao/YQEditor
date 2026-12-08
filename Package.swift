// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "YQEditor",
    platforms: [
        .iOS("26.0")
    ],
    products: [
        .library(name: "YQEditor", targets: ["YQEditor"])
    ],
    targets: [
        .target(name: "YQEditor"),
        .testTarget(name: "YQEditorTests", dependencies: ["YQEditor"])
    ]
)
