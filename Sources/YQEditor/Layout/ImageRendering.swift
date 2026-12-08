@preconcurrency import UIKit

/// 图片的不可变存档内容。
///
/// 这里只保存压缩字节和元数据；完整位图只会在宿主明确请求查看原图时解码。
public final class ImageAttachmentContent: @unchecked Sendable {
    public let id: UUID
    public let originalData: Data
    public let pixelSize: CGSize
    public let contentType: String

    private let metricsLock = NSLock()
    private var thumbnailBuildCountStorage = 0
    private var originalDecodeCountStorage = 0
    private var latestBitmapStorage: ImageThumbnailBitmap?
    private var thumbnailRequestGenerationStorage = 0

    public init(
        id: UUID = UUID(),
        originalData: Data,
        pixelSize: CGSize,
        contentType: String
    ) {
        self.id = id
        self.originalData = originalData
        self.pixelSize = pixelSize
        self.contentType = contentType
    }

    /// 显式解码完整原图。编辑器布局和滚动路径不会调用它。
    public func decodedOriginalImage() -> UIImage? {
        recordOriginalDecode()
        return UIImage(data: originalData)
    }

    var thumbnailBuildCount: Int {
        metricsLock.withLock { thumbnailBuildCountStorage }
    }

    var originalDecodeCount: Int {
        metricsLock.withLock { originalDecodeCountStorage }
    }

    var latestBitmap: ImageThumbnailBitmap? {
        metricsLock.withLock { latestBitmapStorage }
    }

    var latestImage: UIImage? {
        latestBitmap?.image
    }

    func recordThumbnailBuild() {
        metricsLock.withLock { thumbnailBuildCountStorage += 1 }
    }

    func recordDisplayBitmap(_ bitmap: ImageThumbnailBitmap) {
        metricsLock.withLock { latestBitmapStorage = bitmap }
    }

    func beginThumbnailRequest() -> Int {
        metricsLock.withLock {
            thumbnailRequestGenerationStorage += 1
            return thumbnailRequestGenerationStorage
        }
    }

    func installThumbnail(_ bitmap: ImageThumbnailBitmap, generation: Int) -> Bool {
        metricsLock.withLock {
            guard generation == thumbnailRequestGenerationStorage else { return false }
            latestBitmapStorage = bitmap
            return true
        }
    }

    private func recordOriginalDecode() {
        metricsLock.withLock { originalDecodeCountStorage += 1 }
    }
}

/// 已解码的显示位图。`CGImage` 只在后台生成，随后直接交给 CALayer。
final class ImageThumbnailBitmap: @unchecked Sendable {
    let cgImage: CGImage
    let pixelSize: CGSize
    let image: UIImage

    init(cgImage: CGImage, pixelSize: CGSize) {
        self.cgImage = cgImage
        self.pixelSize = pixelSize
        self.image = UIImage(cgImage: cgImage, scale: 1, orientation: .up)
    }

    var byteCost: Int {
        cgImage.bytesPerRow * cgImage.height
    }
}

/// 跨附件和 view provider 共享的缩略图缓存。
///
/// TextKit 可以销毁并重建滚出视口的 view provider；缓存命中时只重新绑定
/// `CALayer.contents`，不会重新解析原图。
final class ImageThumbnailCache: @unchecked Sendable {
    static let shared = ImageThumbnailCache()

    private let cache = NSCache<NSString, ImageThumbnailBitmap>()

    init(countLimit: Int = 64, totalCostLimit: Int = 64 * 1024 * 1024) {
        cache.countLimit = countLimit
        cache.totalCostLimit = totalCostLimit
    }

    static func key(contentID: UUID, targetPixelDimension: Int) -> NSString {
        "\(contentID.uuidString):\(targetPixelDimension)" as NSString
    }

    func bitmap(for contentID: UUID, targetPixelDimension: Int) -> ImageThumbnailBitmap? {
        cache.object(forKey: Self.key(contentID: contentID, targetPixelDimension: targetPixelDimension))
    }

    func insert(_ bitmap: ImageThumbnailBitmap, contentID: UUID, targetPixelDimension: Int) {
        cache.setObject(
            bitmap,
            forKey: Self.key(contentID: contentID, targetPixelDimension: targetPixelDimension),
            cost: bitmap.byteCost
        )
    }

    func removeAll() {
        cache.removeAllObjects()
    }
}

/// 串行合并相同目标的缩略图请求，并在后台完成 ImageIO 降采样。
actor ImageThumbnailPipeline {
    static let shared = ImageThumbnailPipeline()

    typealias Decoder = @Sendable (Data, Int) -> ImageThumbnailBitmap?

    private let cache: ImageThumbnailCache
    private let decoder: Decoder
    private var inFlight: [NSString: Task<ImageThumbnailBitmap?, Never>] = [:]

    init(
        cache: ImageThumbnailCache = .shared,
        decoder: @escaping Decoder = { data, target in
            ImageDownsampler.thumbnailBitmap(from: data, maxPixelDimension: CGFloat(target))
        }
    ) {
        self.cache = cache
        self.decoder = decoder
    }

    func thumbnail(
        for content: ImageAttachmentContent,
        targetPixelDimension: Int
    ) async -> ImageThumbnailBitmap? {
        let target = max(targetPixelDimension, 1)
        if let cached = cache.bitmap(for: content.id, targetPixelDimension: target) {
            return cached
        }

        let key = ImageThumbnailCache.key(contentID: content.id, targetPixelDimension: target)
        if let existing = inFlight[key] {
            return await existing.value
        }

        let data = content.originalData
        let decoder = decoder
        let task = Task.detached(priority: .userInitiated) {
            content.recordThumbnailBuild()
            return decoder(data, target)
        }
        inFlight[key] = task

        let bitmap = await task.value
        inFlight[key] = nil
        if let bitmap {
            cache.insert(bitmap, contentID: content.id, targetPixelDimension: target)
        }
        return bitmap
    }
}
