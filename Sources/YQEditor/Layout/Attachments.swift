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
        guard let bitmap = thumbnailBitmap(from: data, maxPixelDimension: maxPixelDimension) else {
            return nil
        }
        return UIImage(cgImage: bitmap.cgImage, scale: max(scale, 1), orientation: .up)
    }

    static func thumbnailBitmap(
        from data: Data,
        maxPixelDimension: CGFloat
    ) -> ImageThumbnailBitmap? {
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

/// 图片附件：负责文档中的占位、宽高比和 RTFD 存档。
///
/// 显示图只生成一次并缓存为稳定 `UIImage`，TextKit 重绘时不再解码原图。
public final class ImageAttachment: NSTextAttachment {
    public let content: ImageAttachmentContent
    public var originalData: Data { content.originalData }
    public var pixelSize: CGSize { content.pixelSize }

    /// 最近一次成功加载的显示图。缓存同一个 `UIImage` 实例，避免 TextKit
    /// 每次重绘都重新包装 CGImage。
    public var thumbnail: UIImage? {
        content.latestImage
    }
    let thumbnailMaxPixelDimension: CGFloat
    private var displayScale: CGFloat = ImageDownsampler.fallbackScale
    private var requestedThumbnailTarget: Int?
    /// provider 被 TextKit 临时重建时复用同一个显示视图，避免旧视图已丢失
    /// 缩略图层后又拿不到稳定实例。视图只向附件弱引用，不会形成循环。
    private var displayView: ImageAttachmentView?

    public init(
        content: ImageAttachmentContent,
        thumbnailMaxPixelDimension: CGFloat
    ) {
        self.content = content
        self.thumbnailMaxPixelDimension = max(thumbnailMaxPixelDimension, 1)
        // RTFD 的附件文件包装由 NSTextAttachment 自己维护。这里放压缩原图而不是
        // `UIImage`：TextKit 只负责携带字节，显示仍由 view provider 的缩略图层完成，
        // 因此滚动不会走 `image(for:)`，也不会在这里解码完整原图。
        super.init(data: content.originalData, ofType: content.contentType)
        allowsTextAttachmentView = true
        // `bounds` 只作为无文本容器上下文时的初值；编辑器布局使用
        // attachmentBounds(for:...) 的即时结果，不再批量改写它。
        bounds = CGRect(origin: .zero, size: content.pixelSize)
    }

    public override var usesTextAttachmentView: Bool { true }

    /// 兼容旧的构造入口：图片字节、附件身份和显示缓存都通过 content 统一管理。
    public convenience init(
        thumbnail: UIImage?,
        originalData: Data,
        pixelSize: CGSize,
        thumbnailMaxPixelDimension: CGFloat
    ) {
        let content = ImageAttachmentContent(
            originalData: originalData,
            pixelSize: pixelSize,
            contentType: Self.fileType(for: originalData)
        )
        self.init(content: content, thumbnailMaxPixelDimension: thumbnailMaxPixelDimension)
        if let cgImage = thumbnail?.cgImage {
            content.recordDisplayBitmap(
                ImageThumbnailBitmap(cgImage: cgImage, pixelSize: pixelSize)
            )
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 计算显示尺寸。只依赖当前排版宽度，不修改附件状态，也不需要全篇失效。
    func displayBounds(fittingWidth width: CGFloat) -> CGRect {
        let targetWidth = max(width, 1)
        let ratio = pixelSize.height / max(pixelSize.width, 1)
        return CGRect(x: 0, y: 0, width: targetWidth, height: targetWidth * ratio)
    }

    @MainActor
    func makeDisplayView() -> ImageAttachmentView {
        let imageView: ImageAttachmentView
        if let displayView {
            imageView = displayView
        } else {
            imageView = ImageAttachmentView(
                content: content,
                thumbnailMaxPixelDimension: thumbnailMaxPixelDimension
            )
            displayView = imageView
        }
        imageView.textAttachment = self
        ImageAttachmentDisplayRegistry.shared.register(imageView, for: content.id)
        return imageView
    }

    /// 在文本容器宽度已知后设置一次初值。后续 resize 由 TextKit 重新询问 attachmentBounds。
    func setInitialDisplayWidth(_ width: CGFloat) {
        guard width.isFinite, width > 0 else { return }
        bounds = displayBounds(fittingWidth: width)
        requestThumbnail(displayWidth: width, scale: ImageDownsampler.fallbackScale)
    }

    /// 绑定时登记重绘目标，并按当前文本宽度准备显示缩略图。
    @MainActor
    func bind(to view: UIView, displayWidth: CGFloat) {
        displayScale = max(view.traitCollection.displayScale, 1)
        requestThumbnail(displayWidth: displayWidth, scale: displayScale)
    }

    func targetPixelDimension(displayWidth: CGFloat, scale: CGFloat) -> Int {
        let budget = min(max(displayWidth, 1) * max(scale, 1), thumbnailMaxPixelDimension)
        let sourceLongest = max(pixelSize.width, pixelSize.height)
        return Int(max(min(budget, sourceLongest).rounded(), 1))
    }

    func cachedBitmap(for targetPixelDimension: Int) -> ImageThumbnailBitmap? {
        if content.latestBitmap?.pixelSize.width == CGFloat(targetPixelDimension) {
            return content.latestBitmap
        }
        return ImageThumbnailCache.shared.bitmap(
            for: content.id,
            targetPixelDimension: targetPixelDimension
        )
    }

    nonisolated func applyThumbnail(_ bitmap: ImageThumbnailBitmap) {
        content.recordDisplayBitmap(bitmap)
        let contentID = content.id
        Task { @MainActor in
            ImageAttachmentDisplayRegistry.shared.invalidate(contentID)
        }
    }

    private func requestThumbnail(displayWidth: CGFloat, scale: CGFloat) {
        guard displayWidth.isFinite, displayWidth > 1 else { return }
        let target = targetPixelDimension(displayWidth: displayWidth, scale: scale)
        guard requestedThumbnailTarget != target else { return }
        requestedThumbnailTarget = target
        let generation = content.beginThumbnailRequest()

        if let cached = ImageThumbnailCache.shared.bitmap(
            for: content.id,
            targetPixelDimension: target
        ) {
            guard content.installThumbnail(cached, generation: generation) else { return }
            let contentID = content.id
            Task { @MainActor in
                ImageAttachmentDisplayRegistry.shared.invalidate(contentID)
            }
            return
        }

        Task { [content] in
            guard let bitmap = await ImageThumbnailPipeline.shared.thumbnail(
                for: content,
                targetPixelDimension: target
            ) else { return }
            guard content.installThumbnail(bitmap, generation: generation) else { return }
            let contentID = content.id
            await MainActor.run {
                ImageAttachmentDisplayRegistry.shared.invalidate(contentID)
            }
        }
    }

    /// 按 TextKit 2 的附件协议协商尺寸。图片宽度跟随行片段，不写 `bounds`。
    public override func attachmentBounds(
        for attributes: [NSAttributedString.Key: Any],
        location: any NSTextLocation,
        textContainer: NSTextContainer?,
        proposedLineFragment: CGRect,
        position: CGPoint
    ) -> CGRect {
        let containerWidth: CGFloat
        if proposedLineFragment.width > 0 {
            containerWidth = proposedLineFragment.width
        } else if let textContainer, textContainer.size.width > 0 {
            containerWidth = textContainer.size.width - textContainer.lineFragmentPadding * 2
        } else {
            containerWidth = bounds.width
        }
        requestThumbnail(
            displayWidth: containerWidth,
            scale: displayScale
        )
        return displayBounds(fittingWidth: containerWidth)
    }

    /// TextKit 2 通过 view provider 呈现图片，不再逐帧调用 `image(for:)` 绘制。
    public override func viewProvider(
        for parentView: UIView?,
        location: any NSTextLocation,
        textContainer: NSTextContainer?
    ) -> NSTextAttachmentViewProvider? {
        let provider = ImageAttachmentViewProvider(
            textAttachment: self,
            parentView: parentView,
            textLayoutManager: textContainer?.textLayoutManager,
            location: location
        )
        return provider
    }

    /// 点击查看时按需解码完整原图；此方法不在排版或滚动路径调用。
    public func decodedOriginalImage() -> UIImage? {
        content.decodedOriginalImage()
    }

    /// 根据文件头选择 UTI，保证 RTFD 打包时不会把原图误标成 PNG。
    static func fileType(for data: Data) -> String {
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

@MainActor
final class ImageAttachmentDisplayRegistry {
    static let shared = ImageAttachmentDisplayRegistry()

    private final class WeakView {
        weak var view: ImageAttachmentView?

        init(_ view: ImageAttachmentView) {
            self.view = view
        }
    }

    private var views: [UUID: WeakView] = [:]

    func register(_ view: ImageAttachmentView, for contentID: UUID) {
        views[contentID] = WeakView(view)
    }

    func invalidate(_ contentID: UUID) {
        guard let view = views[contentID]?.view else {
            views[contentID] = nil
            return
        }
        view.refreshDisplay()
    }

    /// 文本同步或用户删除附件后调用。view provider 的安装是懒执行的，
    /// 因此这里只移除已经存在、但当前文档已不再引用的旧图层。
    func prune(keeping contentIDs: Set<UUID>) {
        let staleIDs = views.keys.filter { !contentIDs.contains($0) }
        for contentID in staleIDs {
            views[contentID]?.view?.removeFromSuperview()
            views[contentID] = nil
        }
    }

}

/// 图片的视图层。TextKit 只负责放置 view，滚动时由 CALayer 合成缓存位图。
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
        nonisolated(unsafe) let unsafeAttachment = attachment
        view = MainActor.assumeIsolated {
            unsafeAttachment.makeDisplayView()
        }
    }
}

/// 单个附件在屏幕上的显示层。宽度变化时才请求新目标尺寸；滚动和重绘不触发解码。
@MainActor
final class ImageAttachmentView: UIView {
    private let content: ImageAttachmentContent
    private let thumbnailMaxPixelDimension: CGFloat
    private var requestedTargetPixelDimension: Int?
    private var requestGeneration = 0
    weak var textAttachment: ImageAttachment?

    init(
        content: ImageAttachmentContent,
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

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        requestThumbnailIfNeeded()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        requestThumbnailIfNeeded()
    }

    func refreshDisplay() {
        guard let bitmap = content.latestBitmap else { return }
        apply(bitmap)
    }

    /// 编辑后 provider 可能被重建，但显示位图仍在压缩内容缓存里。只补回 CALayer
    /// 内容，不触发缩略图生成或原图解码。
    func refreshDisplayIfNeeded() {
        guard let bitmap = content.latestBitmap else {
            requestThumbnailIfNeeded()
            return
        }
        if (layer.contents as AnyObject?) !== (bitmap.cgImage as AnyObject) {
            apply(bitmap)
        }
    }

    /// 当前视口内的附件必须处于可显示状态。TextKit 重建 fragment 时可能先把
    /// provider view 隐藏或清掉图层，再等下一次滚动才恢复；这里把这些状态
    /// 一起归一化，保证编辑后无需滑动就能重新看到图片。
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

        requestedTargetPixelDimension = target
        requestGeneration += 1
        let generation = requestGeneration

        let cache = ImageThumbnailCache.shared
        if let cached = cache.bitmap(for: content.id, targetPixelDimension: target) {
            apply(cached)
            return
        }

        // 尺寸变化时先保留旧图，后台生成完成前不闪白。
        if let latest = content.latestBitmap {
            layer.contents = latest.cgImage
        }

        let content = content
        Task { [weak self, content] in
            guard let bitmap = await ImageThumbnailPipeline.shared.thumbnail(
                for: content,
                targetPixelDimension: target
            ) else { return }
            guard let self, requestGeneration == generation else { return }
            apply(bitmap)
        }
    }

    private func apply(_ bitmap: ImageThumbnailBitmap) {
        layer.contents = bitmap.cgImage
        content.recordDisplayBitmap(bitmap)
    }

    private func targetPixelDimension(displayWidth: CGFloat, scale: CGFloat) -> Int {
        let budget = min(max(displayWidth, 1) * max(scale, 1), thumbnailMaxPixelDimension)
        let sourceLongest = max(content.pixelSize.width, content.pixelSize.height)
        return Int(max(min(budget, sourceLongest).rounded(), 1))
    }
}
