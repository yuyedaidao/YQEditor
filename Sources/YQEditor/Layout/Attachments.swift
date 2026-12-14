import ImageIO
import UIKit
import UniformTypeIdentifiers

/// 图片元数据读取：只解析文件头，避免为了取尺寸和格式而生成完整位图。
enum ImageMetadata {
    struct Geometry: Sendable, Equatable {
        /// 经 EXIF 方向校正后的视觉像素尺寸。
        let pixelSize: CGSize
        /// 图片的 UTI 类型标识（如 `public.heic`、`public.jpeg`、`public.png`）。
        let contentType: String
    }

    static func geometry(of data: Data) -> Geometry? {
        geometry(of: .data(data))
    }

    static func geometry(of source: YQImageDataSource) -> Geometry? {
        if let imageSource = createCGImageSource(for: source),
           let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
           let rawWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
           let rawHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
           rawWidth > 0, rawHeight > 0
        {
            let orientedSize = applyOrientation(
                CGSize(width: rawWidth, height: rawHeight),
                properties: properties
            )
            let contentType = (CGImageSourceGetType(imageSource) as String?)
                ?? fallbackFileType(for: source)
            return Geometry(pixelSize: orientedSize, contentType: contentType)
        }

        // 少数损坏或特殊容器无法只读元数据时，回落到一次完整解码（UIImage.size 已含方向校正）。
        let fallbackImage: UIImage?
        if let fileURL = source.fileURL {
            fallbackImage = UIImage(contentsOfFile: fileURL.path)
        } else if let data = try? source.loadOriginalData(), !data.isEmpty {
            fallbackImage = UIImage(data: data)
        } else {
            fallbackImage = nil
        }

        guard let fallbackImage else {
            EditorLogger.image.warning("无法解析图片元数据，已放弃读取")
            return nil
        }
        return Geometry(
            pixelSize: CGSize(
                width: max(fallbackImage.size.width * fallbackImage.scale, 1),
                height: max(fallbackImage.size.height * fallbackImage.scale, 1)
            ),
            contentType: fallbackFileType(for: source)
        )
    }

    /// 优先用 `CGImageSourceCreateWithURL` 从磁盘流式读取文件头，避免把整个原图读进内存。
    static func createCGImageSource(for source: YQImageDataSource) -> CGImageSource? {
        if let fileURL = source.fileURL {
            return CGImageSourceCreateWithURL(fileURL as CFURL, nil)
        }
        guard let data = try? source.loadOriginalData(), !data.isEmpty else { return nil }
        return CGImageSourceCreateWithData(data as CFData, nil)
    }

    /// 按 EXIF Orientation 校正像素尺寸：方向 5~8（90°/270° 旋转类）需交换宽高。
    static func applyOrientation(_ rawSize: CGSize, properties: [CFString: Any]) -> CGSize {
        let orientationValue: UInt32? = {
            if let value = properties[kCGImagePropertyOrientation] as? NSNumber {
                return value.uint32Value
            }
            if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
               let value = tiff[kCGImagePropertyTIFFOrientation] as? NSNumber
            {
                return value.uint32Value
            }
            return nil
        }()
        guard let orientationValue,
              let orientation = CGImagePropertyOrientation(rawValue: orientationValue)
        else {
            return rawSize
        }
        switch orientation {
        case .leftMirrored, .right, .rightMirrored, .left:
            return CGSize(width: rawSize.height, height: rawSize.width)
        case .up, .upMirrored, .down, .downMirrored:
            return rawSize
        }
    }

    /// 兜底 UTI 识别：优先读文件扩展名，再检查文件头魔数（覆盖 JPEG / PNG / WebP / GIF / HEIC）。
    static func fallbackFileType(for source: YQImageDataSource) -> String {
        if let fileURL = source.fileURL,
           let ext = fileURL.pathExtension.isEmpty ? nil : fileURL.pathExtension,
           let utType = UTType(filenameExtension: ext),
           utType.conforms(to: .image)
        {
            return utType.identifier
        }
        if let data = try? source.loadOriginalData() {
            return fallbackFileType(for: data)
        }
        return UTType.png.identifier
    }

    static func fallbackFileType(for data: Data) -> String {
        let bytes = [UInt8](data.prefix(12))
        if bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF {
            return UTType.jpeg.identifier
        }
        if bytes.count >= 8,
           bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47
        {
            return UTType.png.identifier
        }
        if bytes.count >= 6,
           bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x38
        {
            return UTType.gif.identifier
        }
        if bytes.count >= 12,
           bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
           bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50
        {
            return UTType.webP.identifier
        }
        if bytes.count >= 12,
           bytes[4] == 0x66, bytes[5] == 0x74, bytes[6] == 0x79, bytes[7] == 0x70
        {
            let brand = String(bytes: bytes[8 ..< 12], encoding: .ascii)
            if brand == "heic" || brand == "heix" || brand == "hevc" || brand == "hevx" {
                return UTType.heic.identifier
            }
            if brand == "mif1" || brand == "msf1" || brand == "heif" {
                return UTType.heif.identifier
            }
        }
        return UTType.png.identifier
    }
}

/// 图片降采样（内部实现）：只负责把位图缩到目标像素尺寸，必要时才走 Core Graphics。
enum ImageDownsampler {
    static func downsampledImage(_ image: UIImage, maxPixelDimension: CGFloat) -> UIImage {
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

    /// 从压缩数据源直接生成目标尺寸缩略图。
    ///
    /// 本地文件通过 `CGImageSourceCreateWithURL` 流式降采样，无需先将整文件读入内存；
    /// 也不会先解出完整原图位图。编辑器滚动性能与低内存占用的核心都在这里。
    static func thumbnail(
        from source: YQImageDataSource,
        maxPixelDimension: CGFloat,
        scale: CGFloat
    ) -> UIImage? {
        guard let bitmap = thumbnailBitmap(from: source, maxPixelDimension: maxPixelDimension) else {
            return nil
        }
        return UIImage(cgImage: bitmap.cgImage, scale: max(scale, 1), orientation: .up)
    }

    static func thumbnail(
        from data: Data,
        maxPixelDimension: CGFloat,
        scale: CGFloat
    ) -> UIImage? {
        thumbnail(from: .data(data), maxPixelDimension: maxPixelDimension, scale: scale)
    }

    static func thumbnailBitmap(
        from data: Data,
        maxPixelDimension: CGFloat
    ) -> ImageThumbnailBitmap? {
        thumbnailBitmap(from: .data(data), maxPixelDimension: maxPixelDimension)
    }

    static func thumbnailBitmap(
        from source: YQImageDataSource,
        maxPixelDimension: CGFloat
    ) -> ImageThumbnailBitmap? {
        guard let imageSource = ImageMetadata.createCGImageSource(for: source),
              let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any],
              let pixelWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let pixelHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              pixelWidth > 0, pixelHeight > 0 else { return nil }

        let orientedSize = ImageMetadata.applyOrientation(
            CGSize(width: pixelWidth, height: pixelHeight),
            properties: properties
        )
        let targetSize = targetPixelSize(for: orientedSize, longestSide: max(maxPixelDimension, 1))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(targetSize.width, targetSize.height),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, options as CFDictionary) else {
            return nil
        }
        return ImageThumbnailBitmap(
            cgImage: cgImage,
            pixelSize: CGSize(width: cgImage.width, height: cgImage.height)
        )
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

/// 清单圆点（内部实现）：行首可点击的附件，勾选状态由段落样式驱动，载入时统一重建。
final class ChecklistAttachment: NSTextAttachment {
    let state: YQParagraphStyle.ChecklistState

    init(state: YQParagraphStyle.ChecklistState, theme: YQEditorTheme) {
        self.state = state
        super.init(data: nil, ofType: nil)
        let symbolName = state == .checked ? "checkmark.circle.fill" : "circle"
        let color = state == .checked ? theme.tintColor : theme.checklistUncheckedColor
        let configuration = UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        image = UIImage(systemName: symbolName, withConfiguration: configuration)?
            .withTintColor(color, renderingMode: .alwaysOriginal)
        bounds = CGRect(x: 0, y: -3, width: 22, height: 22)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// 图片附件（内部实现）：纯文档与布局模型，负责占位几何、宽高比与按需导出。
///
/// 不持有常驻内存的原图 `FileWrapper`，也不持有 UI 视图；显示与缩略图懒加载
/// 全部由所属编辑器的 `ImageAttachmentView` 闭环完成。
final class ImageAttachment: NSTextAttachment {
    let content: YQImageContent
    var source: YQImageDataSource {
        content.source
    }

    var pixelSize: CGSize {
        content.pixelSize
    }

    /// 最近一次成功加载的显示图。未进入视口前为 `nil`。
    var thumbnail: UIImage? {
        content.latestImage
    }

    let thumbnailMaxPixelDimension: CGFloat

    init(
        content: YQImageContent,
        thumbnailMaxPixelDimension: CGFloat
    ) {
        self.content = content
        self.thumbnailMaxPixelDimension = max(thumbnailMaxPixelDimension, 1)
        // 不把原图字节塞进 NSTextAttachment.contents，避免常规编辑与滚动期双份占内存；
        // RTFD 导出时由 `makeExportFileWrapper()` 按需构造文件包装。
        super.init(data: nil, ofType: content.contentType)
        allowsTextAttachmentView = true
        // `bounds` 只作为无文本容器上下文时的初值；编辑器布局使用
        // `attachmentBounds(for:...)` 的即时结果，不回写 `bounds`。
        bounds = CGRect(origin: .zero, size: content.pixelSize)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var usesTextAttachmentView: Bool {
        true
    }

    /// 阻止 TextKit 意外走光栅绘制路径在主线程解码原图。
    override func image(
        forBounds _: CGRect,
        textContainer _: NSTextContainer?,
        characterIndex _: Int
    ) -> UIImage? {
        nil
    }

    override func image(
        for _: CGRect,
        attributes _: [NSAttributedString.Key: Any] = [:],
        location _: any NSTextLocation,
        textContainer _: NSTextContainer?
    ) -> UIImage? {
        nil
    }

    /// 计算显示尺寸：纯函数，不修改任何状态，也不触发缩略图解码。
    func displayBounds(fittingWidth width: CGFloat) -> CGRect {
        let targetWidth = max(width, 1)
        let ratio = pixelSize.height / max(pixelSize.width, 1)
        return CGRect(x: 0, y: 0, width: targetWidth, height: targetWidth * ratio)
    }

    /// 仅在 RTFD 导出副本上按需构造 `FileWrapper`，不回写到运行中附件以保持零内存驻留。
    func makeExportFileWrapper() throws -> FileWrapper {
        let rawData = try content.loadOriginalData()
        let fileExtension = UTType(content.contentType)?.preferredFilenameExtension ?? "png"
        let wrapper = FileWrapper(regularFileWithContents: rawData)
        wrapper.preferredFilename = "\(content.id.uuidString).\(fileExtension)"
        return wrapper
    }

    /// 按 TextKit 2 的附件协议协商尺寸。图片宽度跟随行片段，纯计算无副作用。
    override func attachmentBounds(
        for _: [NSAttributedString.Key: Any],
        location _: any NSTextLocation,
        textContainer: NSTextContainer?,
        proposedLineFragment: CGRect,
        position _: CGPoint
    ) -> CGRect {
        let containerWidth: CGFloat
        if proposedLineFragment.width > 0 {
            containerWidth = proposedLineFragment.width
        } else if let textContainer, textContainer.size.width > 0 {
            containerWidth = textContainer.size.width - textContainer.lineFragmentPadding * 2
        } else {
            containerWidth = bounds.width
        }
        return displayBounds(fittingWidth: containerWidth)
    }

    /// TextKit 2 通过 view provider 呈现图片，不再逐帧调用 `image(for:)` 绘制。
    override func viewProvider(
        for parentView: UIView?,
        location: any NSTextLocation,
        textContainer: NSTextContainer?
    ) -> NSTextAttachmentViewProvider? {
        ImageAttachmentViewProvider(
            textAttachment: self,
            parentView: parentView,
            textLayoutManager: textContainer?.textLayoutManager,
            location: location
        )
    }

    /// 点击查看时按需解码完整原图；此方法不在排版或滚动路径调用。
    func decodedOriginalImage() -> UIImage? {
        content.decodedOriginalImage()
    }
}

/// 实例级图片显示视图注册表：归属于单个 `YQTextView`，彻底避免多编辑器实例互相误删视图。
///
/// 在 provider 被 TextKit 临时重建时按 `content.id` 稳定复用同一个 `ImageAttachmentView`；
/// 附件从当前文档移除时，由 `prune(keeping:)` 取消未完成的解码任务、摘除视图并释放引用。
@MainActor
final class ImageAttachmentDisplayRegistry {
    private var views: [UUID: ImageAttachmentView] = [:]

    func displayView(for attachment: ImageAttachment) -> ImageAttachmentView {
        let contentID = attachment.content.id
        let imageView: ImageAttachmentView
        if let existing = views[contentID] {
            imageView = existing
        } else {
            imageView = ImageAttachmentView(
                content: attachment.content,
                thumbnailMaxPixelDimension: attachment.thumbnailMaxPixelDimension
            )
            views[contentID] = imageView
        }
        imageView.textAttachment = attachment
        return imageView
    }

    func existingView(for contentID: UUID) -> ImageAttachmentView? {
        views[contentID]
    }

    /// 回收已不在当前文档内的旧视图；只影响当前编辑器实例，绝不波及其他编辑器。
    func prune(keeping contentIDs: Set<UUID>) {
        let staleIDs = views.keys.filter { !contentIDs.contains($0) }
        for contentID in staleIDs {
            guard let view = views.removeValue(forKey: contentID) else { continue }
            view.cancelInFlightThumbnailRequest()
            view.removeFromSuperview()
        }
    }

    func removeAll() {
        for view in views.values {
            view.cancelInFlightThumbnailRequest()
            view.removeFromSuperview()
        }
        views.removeAll()
    }
}

/// 图片的视图提供者。TextKit 负责放置 view，滚动时由 `CALayer.contents` 合成缓存位图。
private final class ImageAttachmentViewProvider: NSTextAttachmentViewProvider {
    private weak var parentView: UIView?

    override init(
        textAttachment: NSTextAttachment,
        parentView: UIView?,
        textLayoutManager: NSTextLayoutManager?,
        location: any NSTextLocation
    ) {
        super.init(
            textAttachment: textAttachment,
            parentView: parentView,
            textLayoutManager: textLayoutManager,
            location: location
        )
        self.parentView = parentView
        tracksTextAttachmentViewBounds = true
    }

    override func loadView() {
        guard let attachment = textAttachment as? ImageAttachment else {
            super.loadView()
            return
        }
        assert(Thread.isMainThread, "NSTextAttachmentViewProvider.loadView 必须在主线程调用")
        nonisolated(unsafe) let unsafeAttachment = attachment
        nonisolated(unsafe) let unsafeParent = parentView
        view = MainActor.assumeIsolated {
            if let editor = Self.enclosingEditor(from: unsafeParent) {
                return editor.imageDisplayRegistry.displayView(for: unsafeAttachment)
            }
            let standalone = ImageAttachmentView(
                content: unsafeAttachment.content,
                thumbnailMaxPixelDimension: unsafeAttachment.thumbnailMaxPixelDimension
            )
            standalone.textAttachment = unsafeAttachment
            return standalone
        }
    }

    @MainActor
    private static func enclosingEditor(from view: UIView?) -> YQTextView? {
        var cursor = view
        while let current = cursor {
            if let editor = current as? YQTextView {
                return editor
            }
            cursor = current.superview
        }
        return nil
    }
}

/// 单个附件在屏幕上的显示层（缩略图请求的唯一驱动源）。
///
/// 仅在视图拥有有效宽度后按真实 `displayScale` 懒加载缩略图；滚出窗口时自动取消未完成的解码任务，
/// 尺寸稳定时复用已有 `CALayer.contents`，滚动和重绘不触发解码。
@MainActor
final class ImageAttachmentView: UIView {
    private let content: YQImageContent
    private let thumbnailMaxPixelDimension: CGFloat
    private var requestedTargetPixelDimension: Int?
    private var appliedTargetPixelDimension: Int?
    private var requestGeneration = 0
    private var thumbnailTask: Task<Void, Never>?
    private var wasAttachedToWindow = false
    weak var textAttachment: ImageAttachment?

    init(
        content: YQImageContent,
        thumbnailMaxPixelDimension: CGFloat
    ) {
        self.content = content
        self.thumbnailMaxPixelDimension = max(thumbnailMaxPixelDimension, 1)
        super.init(frame: .zero)
        backgroundColor = UIColor.secondarySystemFill.withAlphaComponent(0.35)
        isUserInteractionEnabled = false
        layer.contentsGravity = .resizeAspect
        layer.masksToBounds = true
        if let current = content.latestBitmap {
            layer.contents = current.cgImage
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        if superview != nil {
            requestThumbnailIfNeeded()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            wasAttachedToWindow = true
            requestThumbnailIfNeeded()
        } else if wasAttachedToWindow {
            wasAttachedToWindow = false
            cancelInFlightThumbnailRequest()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        requestThumbnailIfNeeded()
    }

    /// 取消尚未完成的后台解码任务，并把请求状态回滚到已成功渲染的尺寸，
    /// 确保视图重新进入视口时会补发请求。
    func cancelInFlightThumbnailRequest() {
        guard let task = thumbnailTask else { return }
        task.cancel()
        thumbnailTask = nil
        requestGeneration += 1
        requestedTargetPixelDimension = appliedTargetPixelDimension
    }

    /// 编辑后 provider 可能被重建，但显示位图仍在缓存里。只补回 `CALayer` 内容，
    /// 不触发额外缩略图生成或原图解码；若尚未解码则按当前宽度发起懒加载。
    func refreshDisplayIfNeeded() {
        if let bitmap = content.latestBitmap,
           (layer.contents as AnyObject?) !== (bitmap.cgImage as AnyObject)
        {
            layer.contents = bitmap.cgImage
        }
        requestThumbnailIfNeeded()
    }

    /// 当前视口内的附件必须处于可显示状态。TextKit 重建 fragment 时可能先把
    /// provider view 隐藏或清掉图层，这里把状态归一化，保证编辑后无需滑动即可显示。
    func prepareForPresentation() {
        isHidden = false
        alpha = 1
        refreshDisplayIfNeeded()
    }

    private func requestThumbnailIfNeeded() {
        let width = bounds.width
        guard width.isFinite, width > 1 else { return }

        let scale = max(traitCollection.displayScale, 1)
        let target = targetPixelDimension(displayWidth: width, scale: scale)
        guard requestedTargetPixelDimension != target else { return }

        thumbnailTask?.cancel()
        thumbnailTask = nil
        requestedTargetPixelDimension = target
        requestGeneration += 1
        let generation = requestGeneration

        let cache = ImageThumbnailCache.shared
        if let cached = cache.bitmap(for: content.id, targetPixelDimension: target) {
            apply(cached, targetPixelDimension: target)
            return
        }

        // 尺寸变化时先保留旧图，后台生成完成前不闪白。
        if let latest = content.latestBitmap {
            layer.contents = latest.cgImage
        }

        let content = content
        thumbnailTask = Task { [weak self, content] in
            let bitmap = await ImageThumbnailPipeline.shared.thumbnail(
                for: content,
                targetPixelDimension: target
            )
            guard !Task.isCancelled, let self, self.requestGeneration == generation else { return }
            self.thumbnailTask = nil
            guard let bitmap else {
                // 解码失败时回滚请求状态，允许后续重试。
                self.requestedTargetPixelDimension = self.appliedTargetPixelDimension
                return
            }
            self.apply(bitmap, targetPixelDimension: target)
        }
    }

    private func apply(_ bitmap: ImageThumbnailBitmap, targetPixelDimension: Int) {
        layer.contents = bitmap.cgImage
        appliedTargetPixelDimension = targetPixelDimension
        content.recordDisplayBitmap(bitmap)
    }

    private func targetPixelDimension(displayWidth: CGFloat, scale: CGFloat) -> Int {
        let budget = min(max(displayWidth, 1) * max(scale, 1), thumbnailMaxPixelDimension)
        let sourceLongest = max(content.pixelSize.width, content.pixelSize.height)
        return Int(max(min(budget, sourceLongest).rounded(), 1))
    }
}
