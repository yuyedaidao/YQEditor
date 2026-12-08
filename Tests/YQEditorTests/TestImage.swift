import UIKit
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

/// 测试用图片附件：保持与编辑器相同的缩略图/原图双层结构。
func makeTestImageAttachment(width: CGFloat, height: CGFloat) -> ImageAttachment {
    let data = makeTestImageData(width: width, height: height)
    let thumbnail = ImageDownsampler.thumbnail(
        from: data,
        maxPixelDimension: 1024,
        scale: 1
    ) ?? makeTestImage(width: width, height: height)
    return ImageAttachment(
        thumbnail: thumbnail,
        originalData: data,
        pixelSize: CGSize(width: width, height: height),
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
