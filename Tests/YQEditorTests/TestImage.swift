import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import YQEditor

/// 测试用纯色图：像素尺寸可控，便于断言降采样与缩放比例。
func makeTestImage(width: CGFloat, height: CGFloat) -> UIImage {
    let format = UIGraphicsImageRendererFormat.default()
    format.scale = 1
    return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
        UIColor.systemTeal.setFill()
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    }
}

/// 测试用压缩图数据：模拟相册原图，避免测试直接持有未编码的大位图。
func makeTestImageData(width: CGFloat, height: CGFloat) -> Data {
    let image = makeTestImage(width: width, height: height)
    return image.jpegData(compressionQuality: 0.9) ?? Data()
}

/// 生成带指定 EXIF Orientation 的 JPEG 数据（例如 6 = 竖拍顺时针 90°）。
func makeTestImageData(
    width: CGFloat,
    height: CGFloat,
    orientation: CGImagePropertyOrientation,
    utType: UTType = .jpeg
) -> Data {
    let image = makeTestImage(width: width, height: height)
    guard let cgImage = image.cgImage else { return Data() }
    let buffer = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(
        buffer,
        utType.identifier as CFString,
        1,
        nil
    ) else { return Data() }
    let properties: [CFString: Any] = [
        kCGImagePropertyOrientation: orientation.rawValue
    ]
    CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { return Data() }
    return buffer as Data
}

/// 将测试图片写入临时文件，用于验证磁盘流式读取 `.file(URL)` 路径。
func makeTestImageFileURL(
    width: CGFloat,
    height: CGFloat,
    orientation: CGImagePropertyOrientation = .up,
    utType: UTType = .jpeg
) throws -> URL {
    let data = makeTestImageData(width: width, height: height, orientation: orientation, utType: utType)
    let ext = utType.preferredFilenameExtension ?? "jpg"
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("yqeditor-test-\(UUID().uuidString).\(ext)")
    try data.write(to: url, options: .atomic)
    return url
}

/// 测试用图片附件：保持与编辑器相同的按需数据源与懒加载结构。
func makeTestImageAttachment(width: CGFloat, height: CGFloat) -> ImageAttachment {
    let data = makeTestImageData(width: width, height: height)
    let content = YQImageContent(
        source: .data(data),
        pixelSize: CGSize(width: width, height: height),
        contentType: UTType.jpeg.identifier
    )
    return ImageAttachment(
        content: content,
        thumbnailMaxPixelDimension: 1024
    )
}

@MainActor
func waitUntil(
    timeout: TimeInterval = 3,
    description: String = "条件未在超时前满足",
    condition: @escaping @MainActor () -> Bool
) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        if Date() >= deadline {
            XCTFail(description)
            return
        }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
}
