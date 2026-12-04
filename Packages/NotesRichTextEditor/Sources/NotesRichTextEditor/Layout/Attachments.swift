@preconcurrency import UIKit

/// 图片元数据读取：只解析文件头，避免为了取尺寸而生成完整位图。
enum ImageMetadata {
    struct Geometry {
        let pixelSize: CGSize
    }

    static func geometry(of data: Data) -> Geometry? {
        guard !data.isEmpty else { return nil }
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
           let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
           width > 0, height > 0 {
            return Geometry(pixelSize: CGSize(width: width, height: height))
        }
        // 少数损坏或特殊容器格式无法只读元数据时，回落到一次完整解码。
        guard let image = UIImage(data: data) else { return nil }
        return Geometry(
            pixelSize: CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        )
    }
}

/// 图片降采样：只负责把位图缩到目标像素尺寸，必要时才走 Core Graphics。
public enum ImageDownsampler {
    /// 纯内核调用时的默认像素倍率。
    ///
    /// 编辑器视图在布局时使用自己的 `traitCollection.displayScale` 重新计算；
    /// 这里只用于没有视图上下文的插入与测试。
    static let fallbackScale: CGFloat = 2

    public static func downsampledImage(_ image: UIImage, maxPixelDimension: CGFloat) -> UIImage {
        let pixelSize = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let longest = max(pixelSize.width, pixelSize.height)
        guard longest > maxPixelDimension, longest > 0 else { return image }

        let target = targetPixelSize(for: pixelSize, longestSide: maxPixelDimension)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: target, format: format)
        return renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: target)) }
    }

    /// 从压缩数据直接生成目标尺寸缩略图。
    ///
    /// 使用 `CGImageSource` 的 thumbnail API 时，ImageIO 可以在解码阶段就按目标尺寸采样，
    /// 不会先解出一张 4000×3000 的完整位图。编辑器滚动性能的核心就在这里。
    public static func thumbnail(
        from data: Data,
        maxPixelDimension: CGFloat,
        scale: CGFloat
    ) -> UIImage? {
        guard !data.isEmpty else { return nil }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let pixelWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let pixelHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              pixelWidth > 0, pixelHeight > 0 else { return nil }

        let sourceSize = CGSize(width: pixelWidth, height: pixelHeight)
        let targetSize = targetPixelSize(for: sourceSize, longestSide: maxPixelDimension)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(targetSize.width, targetSize.height)
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage, scale: max(scale, 1), orientation: .up)
    }

    /// 等比计算像素目标尺寸；最长边不超过 `longestSide`。
    static func targetPixelSize(for source: CGSize, longestSide: CGFloat) -> CGSize {
        let longest = max(source.width, source.height)
        guard longest > longestSide, longest > 0 else {
            return CGSize(width: max(floor(source.width), 1), height: max(floor(source.height), 1))
        }
        let ratio = longestSide / longest
        return CGSize(width: max(floor(source.width * ratio), 1), height: max(floor(source.height * ratio), 1))
    }
}

/// 清单圆点：行首可点击的附件，勾选状态由段落样式驱动，载入时统一重建。
public final class ChecklistAttachment: NSTextAttachment {
    public let state: ParagraphStyle.ChecklistState

    public init(state: ParagraphStyle.ChecklistState, theme: EditorTheme) {
        self.state = state
        super.init(data: nil, ofType: nil)
        let symbolName = state == .checked ? "checkmark.circle.fill" : "circle"
        let color = state == .checked ? theme.tintColor : theme.checklistUncheckedColor
        let configuration = UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        image = UIImage(systemName: symbolName, withConfiguration: configuration)?
            .withTintColor(color, renderingMode: .alwaysOriginal)
        bounds = CGRect(x: 0, y: -3, width: 22, height: 22)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// 图片附件：缩略图用于编辑器绘制，原图数据用于 RTFD 存档和查看。
///
/// `NSTextAttachment.image` 与 `contents` / `fileWrapper` 在 UIKit 中互斥：
/// 设置 `image` 会清空存档内容。因此这里不直接使用 `image`，而是覆写 TextKit 2
/// 的绘制方法返回缩略图，同时让 `fileWrapper` 始终承载完整原图。
public final class ImageAttachment: NSTextAttachment {
    /// 编辑器绘制用缩略图。尺寸受显示宽度与缩略图像素上限约束。
    public private(set) var thumbnail: UIImage
    /// 完整原图的压缩数据。仅在插入、RTFD 往返和用户点击查看时读取。
    public let originalData: Data
    /// 原图像素尺寸，用于保持宽高比，避免每次布局重新解码原图。
    public let pixelSize: CGSize
    /// 生成缩略图时使用的长边像素上限。
    private let thumbnailMaxPixelDimension: CGFloat

    public init(
        thumbnail: UIImage,
        originalData: Data,
        pixelSize: CGSize,
        thumbnailMaxPixelDimension: CGFloat
    ) {
        self.thumbnail = thumbnail
        self.originalData = originalData
        self.pixelSize = pixelSize
        self.thumbnailMaxPixelDimension = max(thumbnailMaxPixelDimension, 1)
        super.init(data: originalData, ofType: Self.fileType(for: originalData))
        // 附件初值跟随原图宽高比；编辑器首次布局后会统一改成当前编辑区宽度。
        bounds = CGRect(origin: .zero, size: pixelSize)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 让 TextKit 2 原生绘制缩略图。
    ///
    /// 继续走原生附件绘制，避免 `NSTextAttachmentViewProvider` 在滚出视口后
    /// 被 TextKit 丢弃导致图片变白；返回的是已经缓存的缩略图，滚动时没有解码成本。
    public override func image(
        for bounds: CGRect,
        attributes: [NSAttributedString.Key: Any],
        location: any NSTextLocation,
        textContainer: NSTextContainer?
    ) -> UIImage? {
        thumbnail
    }

    /// 按指定宽度等比更新显示尺寸；宽度已一致（半像素内）时返回 `false`，避免布局反复失效。
    @discardableResult
    func updateDisplayWidth(_ width: CGFloat) -> Bool {
        let targetWidth = max(width, 1)
        guard abs(bounds.width - targetWidth) > 0.5 else { return false }
        let ratio = pixelSize.height / max(pixelSize.width, 1)
        bounds = CGRect(x: 0, y: 0, width: targetWidth, height: targetWidth * ratio)
        return true
    }

    /// 在显示宽度或屏幕 scale 变化时重建缩略图。
    ///
    /// 目标像素 = min(显示宽度 × scale, 缩略图长边上限)，同时不超过原图本身。
    /// 返回是否真的替换了缩略图，调用方据此决定是否触发布局失效。
    @discardableResult
    func refreshThumbnail(displayWidth: CGFloat, scale: CGFloat) -> Bool {
        let safeWidth = max(displayWidth, 1)
        let safeScale = max(scale, 1)
        let budget = min(safeWidth * safeScale, thumbnailMaxPixelDimension)
        let sourceLongest = max(pixelSize.width, pixelSize.height)
        let targetLongest = min(budget, sourceLongest)
        let currentLongest = max(thumbnail.size.width, thumbnail.size.height) * thumbnail.scale

        // 目标尺寸和当前缩略图差别在 1px 内就不重建，避免拖动/滚动时反复解码。
        guard abs(currentLongest - targetLongest) > 1 else { return false }

        guard let refreshed = ImageDownsampler.thumbnail(
            from: originalData,
            maxPixelDimension: targetLongest,
            scale: 1
        ) else { return false }
        thumbnail = refreshed
        return true
    }

    /// 点击查看时解码完整原图。
    ///
    /// 这一步故意不在布局或滚动路径调用；只在用户明确点击图片后执行。
    public func decodedOriginalImage() -> UIImage? {
        UIImage(data: originalData)
    }

    /// 根据文件头选择 UTI，保证 RTFD 打包时不会把原图误标成 PNG。
    private static func fileType(for data: Data) -> String {
        let bytes = [UInt8](data.prefix(12))
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF {
            return "public.jpeg"
        }
        if bytes.count >= 12,
           bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
           bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50 {
            return "org.webmproject.webp"
        }
        return "public.png"
    }
}
