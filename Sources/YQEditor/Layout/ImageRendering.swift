import OSLog
import UIKit

/// SDK 内部统一日志入口：仅用于异常、降级与调试路径，避免在滚动与输入热路径产生额外开销。
enum EditorLogger {
    static let editor = Logger(subsystem: "com.yq.editor", category: "editor")
    static let image = Logger(subsystem: "com.yq.editor", category: "image")
    static let document = Logger(subsystem: "com.yq.editor", category: "document")
}

/// 自定义原图数据源协议：供宿主对接加密存储、数据库 Blob、沙盒文件或自定义缓存系统。
public protocol YQImageDataProvider: Sendable {
    /// 按需读取完整压缩原图字节（仅在缩略图解码、RTFD 导出或查看原图时调用）。
    func loadOriginalData() throws -> Data

    /// 可选的本地文件 URL。提供时 ImageIO 会直接流式读取磁盘文件，避免先把整文件读入内存。
    var localFileURL: URL? { get }
}

public extension YQImageDataProvider {
    var localFileURL: URL? { nil }
}

/// 图片原始压缩数据的存储源。
///
/// 推荐优先使用 `.file(URL)` 或 `.provider(...)`，让大文档中的原图按需从磁盘流式读取，
/// 避免几十张高清原图同时常驻内存触发 OOM。
public enum YQImageDataSource: Sendable {
    /// 本地磁盘文件（推荐）：元数据解析、缩略图降采样与原图查看均按需流式读取。
    case file(URL)
    /// 内存中的压缩字节（适合小图、临时内容或单元测试）。
    case data(Data)
    /// 宿主自定义的按需加载源。
    case provider(any YQImageDataProvider)

    /// 当底层指向本地磁盘文件时返回对应 URL；否则返回 `nil`。
    public var fileURL: URL? {
        switch self {
        case .file(let url):
            return url.isFileURL ? url : nil
        case .data:
            return nil
        case .provider(let provider):
            guard let url = provider.localFileURL, url.isFileURL else { return nil }
            return url
        }
    }

    /// 按需读取完整压缩原图字节（建议在后台线程调用）。
    ///
    /// 本地文件使用 `.mappedIfSafe` 内存映射，系统在内存吃紧时可直接回收页缓存，不占脏内存。
    public func loadOriginalData() throws -> Data {
        switch self {
        case .file(let url):
            return try Data(contentsOf: url, options: .mappedIfSafe)
        case .data(let data):
            return data
        case .provider(let provider):
            return try provider.loadOriginalData()
        }
    }

    /// 将内存中的 `UIImage` 编码为压缩数据并包装为数据源（仅在没有原始文件时使用）。
    public static func encoded(from image: UIImage, jpegQuality: CGFloat = 0.95) -> YQImageDataSource? {
        let clampedQuality = min(max(jpegQuality, 0), 1)
        guard let data = image.pngData() ?? image.jpegData(compressionQuality: clampedQuality) else {
            return nil
        }
        return .data(data)
    }
}

/// 图片的不可变存档内容与按需读取句柄。
///
/// 不持有常驻内存的解码位图；完整原图仅在宿主主动查看原图或导出 RTFD 时按需读取。
public final class YQImageContent: @unchecked Sendable {
    public let id: UUID
    public let source: YQImageDataSource
    /// 经 EXIF 方向校正后的视觉像素尺寸。
    public let pixelSize: CGSize
    /// 原始数据的 UTI（如 `public.heic`、`public.jpeg`、`public.png`）。
    public let contentType: String

    private let metricsLock = NSLock()
    private var thumbnailBuildCountStorage = 0
    private var originalDecodeCountStorage = 0
    private var latestBitmapStorage: ImageThumbnailBitmap?

    public init(
        id: UUID = UUID(),
        source: YQImageDataSource,
        pixelSize: CGSize,
        contentType: String
    ) {
        self.id = id
        self.source = source
        self.pixelSize = CGSize(width: max(pixelSize.width, 1), height: max(pixelSize.height, 1))
        self.contentType = contentType
    }

    /// 按需读取完整压缩原图字节（应在后台线程调用）。
    public func loadOriginalData() throws -> Data {
        try source.loadOriginalData()
    }

    /// 显式解码完整原图（应在后台线程调用）。编辑器布局和滚动路径不会调用它。
    public func decodedOriginalImage() -> UIImage? {
        recordOriginalDecode()
        if let fileURL = source.fileURL {
            return UIImage(contentsOfFile: fileURL.path)
        }
        do {
            let data = try source.loadOriginalData()
            return UIImage(data: data)
        } catch {
            EditorLogger.image.warning("读取原图数据失败（id=\(self.id.uuidString, privacy: .public)）：\(error.localizedDescription, privacy: .public)")
            return nil
        }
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

    private func recordOriginalDecode() {
        metricsLock.withLock { originalDecodeCountStorage += 1 }
    }
}

/// 已解码的显示位图。`CGImage` 只在后台生成，随后直接交给 `CALayer.contents`。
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

/// 跨附件和 view provider 共享的有界缩略图缓存。
///
/// TextKit 重建滚出视口的 view provider 时，缓存命中即可直接复用 `CALayer.contents`；
/// 系统发出内存警告时自动清空缓存，降低 OOM 风险。
final class ImageThumbnailCache: @unchecked Sendable {
    static let shared = ImageThumbnailCache()

    private let cache = NSCache<NSString, ImageThumbnailBitmap>()
    private var memoryWarningObserver: NSObjectProtocol?

    init(countLimit: Int = 64, totalCostLimit: Int = 64 * 1024 * 1024) {
        cache.countLimit = max(countLimit, 1)
        cache.totalCostLimit = max(totalCostLimit, 1)
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.removeAll()
            EditorLogger.image.debug("收到系统内存警告，已清理缩略图缓存")
        }
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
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

/// 有界并发的缩略图后台解码管线：
/// 1. 合并相同 `(contentID, targetPixelDimension)` 的并发请求；
/// 2. 限制同时运行的 ImageIO 解码任务上限（默认 3），避免多图进入或旋转时 CPU/内存飙升；
/// 3. 支持引用计数式安全取消——只有当某个 key 的全部等待者都取消时才取消底层解码任务。
actor ImageThumbnailPipeline {
    static let shared = ImageThumbnailPipeline()

    typealias Decoder = @Sendable (YQImageDataSource, Int) -> ImageThumbnailBitmap?

    private struct InFlightEntry {
        let id: UUID
        let task: Task<ImageThumbnailBitmap?, Never>
        var waiters: Set<UUID>
    }

    private let cache: ImageThumbnailCache
    private let decoder: Decoder
    private let maxConcurrentDecodes: Int

    private var inFlight: [String: InFlightEntry] = [:]
    private var activeDecodeCount = 0
    private var slotWaiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    init(
        cache: ImageThumbnailCache = .shared,
        maxConcurrentDecodes: Int = 3,
        decoder: @escaping Decoder = { source, target in
            ImageDownsampler.thumbnailBitmap(from: source, maxPixelDimension: CGFloat(target))
        }
    ) {
        self.cache = cache
        self.maxConcurrentDecodes = max(maxConcurrentDecodes, 1)
        self.decoder = decoder
    }

    func thumbnail(
        for content: YQImageContent,
        targetPixelDimension: Int
    ) async -> ImageThumbnailBitmap? {
        let target = max(targetPixelDimension, 1)
        if let cached = cache.bitmap(for: content.id, targetPixelDimension: target) {
            return cached
        }
        if Task.isCancelled { return nil }

        let key = "\(content.id.uuidString):\(target)"
        let waiterID = UUID()
        let entryID: UUID
        let task: Task<ImageThumbnailBitmap?, Never>

        if var existing = inFlight[key] {
            existing.waiters.insert(waiterID)
            inFlight[key] = existing
            entryID = existing.id
            task = existing.task
        } else {
            let newEntryID = UUID()
            let newTask = Task { [weak self] () -> ImageThumbnailBitmap? in
                guard let self else { return nil }
                return await self.executeDecode(for: content, target: target)
            }
            inFlight[key] = InFlightEntry(id: newEntryID, task: newTask, waiters: [waiterID])
            entryID = newEntryID
            task = newTask
        }

        let bitmap = await withTaskCancellationHandler {
            await task.value
        } onCancel: { [weak self, key, waiterID, entryID] in
            Task { await self?.removeWaiter(waiterID, for: key, entryID: entryID) }
        }

        removeWaiter(waiterID, for: key, entryID: entryID)
        return Task.isCancelled ? nil : bitmap
    }

    private func executeDecode(
        for content: YQImageContent,
        target: Int
    ) async -> ImageThumbnailBitmap? {
        guard await acquireSlot() else { return nil }
        defer { releaseSlot() }
        guard !Task.isCancelled else { return nil }

        let source = content.source
        let decoder = self.decoder
        let bitmap = await Task.detached(priority: .userInitiated) { () -> ImageThumbnailBitmap? in
            guard !Task.isCancelled else { return nil }
            content.recordThumbnailBuild()
            return decoder(source, target)
        }.value

        if let bitmap {
            cache.insert(bitmap, contentID: content.id, targetPixelDimension: target)
        } else if !Task.isCancelled {
            EditorLogger.image.warning("缩略图生成失败（id=\(content.id.uuidString, privacy: .public), target=\(target)）")
        }
        return bitmap
    }

    private func removeWaiter(_ waiterID: UUID, for key: String, entryID: UUID) {
        guard var entry = inFlight[key], entry.id == entryID else { return }
        guard entry.waiters.remove(waiterID) != nil else { return }
        if entry.waiters.isEmpty {
            inFlight[key] = nil
            entry.task.cancel()
        } else {
            inFlight[key] = entry
        }
    }

    private func acquireSlot() async -> Bool {
        if Task.isCancelled { return false }
        if activeDecodeCount < maxConcurrentDecodes {
            activeDecodeCount += 1
            return true
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                if activeDecodeCount < maxConcurrentDecodes {
                    activeDecodeCount += 1
                    continuation.resume(returning: true)
                    return
                }
                slotWaiters.append((id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelSlotWaiter(id: waiterID) }
        }
    }

    private func cancelSlotWaiter(id: UUID) {
        guard let index = slotWaiters.firstIndex(where: { $0.id == id }) else { return }
        let entry = slotWaiters.remove(at: index)
        entry.continuation.resume(returning: false)
    }

    private func releaseSlot() {
        if !slotWaiters.isEmpty {
            let next = slotWaiters.removeFirst()
            next.continuation.resume(returning: true)
            return
        }
        activeDecodeCount = max(activeDecodeCount - 1, 0)
    }
}
