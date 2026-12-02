// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "NotesRichTextEditor",
    platforms: [
        .iOS("26.0")
    ],
    products: [
        .library(name: "NotesRichTextEditor", targets: ["NotesRichTextEditor"])
    ],
    targets: [
        .target(name: "NotesRichTextEditor"),
        .testTarget(name: "NotesRichTextEditorTests", dependencies: ["NotesRichTextEditor"])
    ]
)
