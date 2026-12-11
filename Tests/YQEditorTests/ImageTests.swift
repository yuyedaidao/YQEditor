import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import YQEditor

@MainActor
final class ImageTests: XCTestCase {
    func testDownsampleCapsLongestSideAndKeepsAspectRatio() {
        let image = makeTestImage(width: 4000, height: 3000)
        let downsampled = ImageDownsampler.downsampledImage(image, maxPixelDimension: 2048)

        XCTAssertLessThanOrEqual(max(downsampled.size.width, downsampled.size.height), 2048)
        XCTAssertEqual(downsampled.size.width / downsampled.size.height, 4000.0 / 3000.0, accuracy: 0.01)
    }

    func testSmallImageIsUntouched() {
        let image = makeTestImage(width: 300, height: 200)
        let downsampled = ImageDownsampler.downsampledImage(image, maxPixelDimension: 2048)
        XCTAssertEqual(downsampled.size, image.size)
    }

    func testInsertImageCreatesOwnParagraph() {
        let session = YQEditorSession()
        session.setDocument(NSAttributedString(string: "上面的文字"))

        let caret = session.insertImage(
            makeTestImage(width: 400, height: 300),
            at: NSRange(location: session.text.length, length: 0),
            maxWidth: 320
        )

        XCTAssertGreaterThan(caret, 0)
        let paragraphs = YQParagraphEditing.paragraphRanges(in: session.text)
        let imageParagraph = paragraphs.first { paragraph in
            guard paragraph.length > 0 else { return false }
            return session.text.attribute(.attachment, at: paragraph.location, effectiveRange: nil) is ImageAttachment
        }
        XCTAssertNotNil(imageParagraph, "图片应独占一个段落")
        if let attachment = session.text.attribute(.attachment, at: imageParagraph!.location, effectiveRange: nil) as? ImageAttachment {
            XCTAssertEqual(attachment.bounds.width, 320, accuracy: 0.5, "图片应铺满传入的可用宽度")
            XCTAssertEqual(attachment.bounds.height / attachment.bounds.width, 3.0 / 4.0, accuracy: 0.01)
            XCTAssertNil(attachment.contents, "运行期附件不应在 NSTextAttachment 中重复持有原图字节")
            XCTAssertNil(attachment.fileWrapper, "运行期附件不应在 NSTextAttachment 中常驻 FileWrapper")
        }
    }

    func testSmallImageStillUsesFullAvailableWidth() throws {
        let session = YQEditorSession()
        session.insertImage(
            makeTestImage(width: 80, height: 40),
            at: NSRange(location: 0, length: 0),
            maxWidth: 320
        )

        let attachment = try XCTUnwrap(
            session.text.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment
        )
        XCTAssertEqual(attachment.bounds.width, 320, accuracy: 0.5, "小图不再按原图像素宽度截断，也铺满编辑区")
        XCTAssertEqual(attachment.bounds.height, 160, accuracy: 0.5)
    }

    func testInsertImageWithoutLaidOutWidthStillGetsPositiveBounds() throws {
        let session = YQEditorSession()
        session.setDocument(NSAttributedString(string: "文字"))

        session.insertImage(makeTestImage(width: 400, height: 200), at: NSRange(location: 2, length: 0), maxWidth: 0)

        let attachment = try XCTUnwrap(
            session.text.attribute(.attachment, at: 3, effectiveRange: nil) as? NSTextAttachment
        )
        XCTAssertGreaterThan(
            attachment.bounds.width,
            0,
            "视图未布局时保留图片自身宽度作为初值，首次布局再改为满宽"
        )
        XCTAssertEqual(attachment.bounds.width, 400, accuracy: 0.5)
    }

    func testImageSurvivesRTFDRoundTripAndSupportsDiskSpillover() throws {
        let fileURL = try makeTestImageFileURL(width: 400, height: 200)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let originalData = try Data(contentsOf: fileURL)

        let session = YQEditorSession()
        session.setDocument(NSAttributedString(string: "说明文字"))
        session.insertImage(
            fileURL: fileURL,
            at: NSRange(location: session.text.length, length: 0),
            maxWidth: 320
        )

        let exportedData = try YQEditorDocument.data(from: session.text)
        var spilledURLs: [URL] = []
        defer { spilledURLs.forEach { try? FileManager.default.removeItem(at: $0) } }

        let restored = try YQEditorDocument.attributedString(
            from: exportedData,
            imageSourceBuilder: { data, contentType in
                let ext = UTType(contentType)?.preferredFilenameExtension ?? "img"
                let targetURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("yqeditor-restored-\(UUID().uuidString).\(ext)")
                try data.write(to: targetURL, options: .atomic)
                spilledURLs.append(targetURL)
                return .file(targetURL)
            }
        )

        var found: ImageAttachment?
        restored.enumerateAttribute(.attachment, in: NSRange(location: 0, length: restored.length)) { value, _, _ in
            if let attachment = value as? ImageAttachment {
                found = attachment
            }
        }
        let attachment = try XCTUnwrap(found, "RTFD 往返后应保留图片附件")
        XCTAssertNil(attachment.thumbnail, "还原文档时不应同步解码或生成缩略图")
        XCTAssertNotNil(attachment.source.fileURL, "传入 imageSourceBuilder 后还原图片应落盘为 .file(URL)")
        XCTAssertEqual(try attachment.content.loadOriginalData(), originalData, "原图压缩数据必须随 RTFD 完整保留")
        XCTAssertEqual(attachment.pixelSize, CGSize(width: 400, height: 200))
    }

    func testRTFDRestoresImageEvenWhenStylesTableIsMissing() throws {
        let session = YQEditorSession()
        session.insertImage(originalData: makeTestImageData(width: 300, height: 150), at: NSRange(location: 0, length: 0), maxWidth: 300)
        let exported = try YQEditorDocument.data(from: session.text)
        var payload = try XCTUnwrap(
            try PropertyListSerialization.propertyList(from: exported, format: nil) as? [String: Any]
        )
        payload.removeValue(forKey: "paragraphStyles")
        let stripped = try PropertyListSerialization.data(fromPropertyList: payload, format: .binary, options: 0)

        let restored = try YQEditorDocument.attributedString(from: stripped)
        var found: ImageAttachment?
        restored.enumerateAttribute(.attachment, in: NSRange(location: 0, length: restored.length)) { value, _, _ in
            if let attachment = value as? ImageAttachment { found = attachment }
        }
        XCTAssertNotNil(found, "缺少样式表时也必须还原 ImageAttachment，不能返回系统默认空附件")
    }

    func testExifPortraitOrientationSwapsGeometryAndMatchesThumbnail() throws {
        // 传感器原始尺寸为横图 1200×800，EXIF Orientation = .right (6) 表示竖拍顺时针旋转 90° → 视觉应为 800×1200。
        let portraitData = makeTestImageData(width: 1200, height: 800, orientation: .right, utType: .jpeg)
        let geometry = try XCTUnwrap(ImageMetadata.geometry(of: portraitData))

        XCTAssertEqual(geometry.pixelSize.width, 800, accuracy: 0.5, "竖拍 EXIF 方向 6 必须交换宽高")
        XCTAssertEqual(geometry.pixelSize.height, 1200, accuracy: 0.5)
        XCTAssertEqual(geometry.contentType, UTType.jpeg.identifier)

        let bitmap = try XCTUnwrap(ImageDownsampler.thumbnailBitmap(from: .data(portraitData), maxPixelDimension: 600))
        XCTAssertLessThan(bitmap.pixelSize.width, bitmap.pixelSize.height, "降采样缩略图应保持竖图方向")
        XCTAssertEqual(
            bitmap.pixelSize.width / bitmap.pixelSize.height,
            geometry.pixelSize.width / geometry.pixelSize.height,
            accuracy: 0.02,
            "占位几何宽高比必须与缩略图方向严格一致"
        )
    }

    func testMetadataDetectsRealUTIForMultipleFormats() throws {
        let jpegData = makeTestImageData(width: 100, height: 80, orientation: .up, utType: .jpeg)
        XCTAssertEqual(ImageMetadata.geometry(of: jpegData)?.contentType, UTType.jpeg.identifier)

        let pngData = makeTestImageData(width: 100, height: 80, orientation: .up, utType: .png)
        XCTAssertEqual(ImageMetadata.geometry(of: pngData)?.contentType, UTType.png.identifier)

        let gifData = makeTestImageData(width: 100, height: 80, orientation: .up, utType: .gif)
        XCTAssertEqual(ImageMetadata.geometry(of: gifData)?.contentType, UTType.gif.identifier)

        // 校验魔数兜底可识别 HEIC 品牌头（ftypheic）。
        let fakeHeicHeader = Data([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, 0x68, 0x65, 0x69, 0x63])
        XCTAssertEqual(ImageMetadata.fallbackFileType(for: fakeHeicHeader), UTType.heic.identifier)
    }

    func testDiskBackedImageStreamsThumbnailAndDecodesOriginalOnDemand() async throws {
        let fileURL = try makeTestImageFileURL(width: 1200, height: 900)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let geometry = try XCTUnwrap(ImageMetadata.geometry(of: .file(fileURL)))
        let content = YQImageContent(
            source: .file(fileURL),
            pixelSize: geometry.pixelSize,
            contentType: geometry.contentType
        )
        let pipeline = ImageThumbnailPipeline(
            cache: ImageThumbnailCache(countLimit: 8, totalCostLimit: 16 * 1024 * 1024)
        )

        let generated = await pipeline.thumbnail(for: content, targetPixelDimension: 512)
        let bitmap = try XCTUnwrap(generated)
        XCTAssertLessThanOrEqual(max(bitmap.pixelSize.width, bitmap.pixelSize.height), 512.5)
        XCTAssertEqual(content.thumbnailBuildCount, 1)
        XCTAssertEqual(content.originalDecodeCount, 0)

        let original = try XCTUnwrap(content.decodedOriginalImage())
        XCTAssertEqual(original.size.width * original.scale, 1200, accuracy: 1)
        XCTAssertEqual(original.size.height * original.scale, 900, accuracy: 1)
        XCTAssertEqual(content.originalDecodeCount, 1)
    }

    func testCustomImageDataProviderLoadsOnDemand() async throws {
        final class CountingProvider: YQImageDataProvider, @unchecked Sendable {
            private let data: Data
            private let lock = NSLock()
            private var loadCountStorage = 0

            init(data: Data) { self.data = data }

            var loadCount: Int { lock.withLock { loadCountStorage } }

            func loadOriginalData() throws -> Data {
                lock.withLock { loadCountStorage += 1 }
                return data
            }
        }

        let provider = CountingProvider(data: makeTestImageData(width: 800, height: 600))
        let content = YQImageContent(
            source: .provider(provider),
            pixelSize: CGSize(width: 800, height: 600),
            contentType: UTType.jpeg.identifier
        )
        XCTAssertEqual(provider.loadCount, 0, "构造附件内容时不应提前读取原图数据")

        let pipeline = ImageThumbnailPipeline(
            cache: ImageThumbnailCache(countLimit: 4, totalCostLimit: 8 * 1024 * 1024)
        )
        let bitmap = await pipeline.thumbnail(for: content, targetPixelDimension: 400)
        XCTAssertNotNil(bitmap)
        XCTAssertEqual(provider.loadCount, 1, "首次生成缩略图才按需调用 provider")
    }

    func testLargeImageThumbnailIsBoundedAndDoesNotDecodeOriginal() async throws {
        let data = makeTestImageData(width: 1200, height: 900)
        let content = YQImageContent(
            source: .data(data),
            pixelSize: CGSize(width: 1200, height: 900),
            contentType: UTType.jpeg.identifier
        )
        let pipeline = ImageThumbnailPipeline(
            cache: ImageThumbnailCache(countLimit: 8, totalCostLimit: 16 * 1024 * 1024)
        )

        let generated = await pipeline.thumbnail(for: content, targetPixelDimension: 1024)
        let bitmap = try XCTUnwrap(generated)

        XCTAssertLessThanOrEqual(
            max(bitmap.pixelSize.width, bitmap.pixelSize.height),
            1024.5,
            "编辑器缩略图长边不得超过主题上限"
        )
        XCTAssertEqual(
            bitmap.pixelSize.width / bitmap.pixelSize.height,
            4.0 / 3.0,
            accuracy: 0.02
        )
        XCTAssertEqual(content.thumbnailBuildCount, 1)
        XCTAssertEqual(content.originalDecodeCount, 0, "缩略图路径不能完整解码原图")
        XCTAssertEqual(try content.loadOriginalData(), data, "缩略图不应替换掉原始压缩数据")
    }

    func testConcurrentThumbnailRequestsShareOneDecode() async throws {
        let data = makeTestImageData(width: 2000, height: 1000)
        let content = YQImageContent(
            source: .data(data),
            pixelSize: CGSize(width: 2000, height: 1000),
            contentType: UTType.jpeg.identifier
        )
        let pipeline = ImageThumbnailPipeline(
            cache: ImageThumbnailCache(countLimit: 8, totalCostLimit: 16 * 1024 * 1024)
        )

        async let first = pipeline.thumbnail(for: content, targetPixelDimension: 512)
        async let second = pipeline.thumbnail(for: content, targetPixelDimension: 512)
        let (firstBitmap, secondBitmap) = await (first, second)

        XCTAssertNotNil(firstBitmap)
        XCTAssertNotNil(secondBitmap)
        XCTAssertEqual(
            content.thumbnailBuildCount,
            1,
            "相同内容和目标尺寸的并发请求必须合并成一次后台生成"
        )
        XCTAssertEqual(content.originalDecodeCount, 0)
    }

    func testPipelineEnforcesMaxConcurrentDecodes() async throws {
        final class ConcurrencyTracker: @unchecked Sendable {
            private let lock = NSLock()
            private var active = 0
            private var peak = 0

            func enter() {
                lock.withLock {
                    active += 1
                    peak = max(peak, active)
                }
            }

            func leave() {
                lock.withLock { active -= 1 }
            }

            var maxObserved: Int { lock.withLock { peak } }
        }

        let tracker = ConcurrencyTracker()
        let sampleData = makeTestImageData(width: 200, height: 100)
        let maxConcurrency = 2
        let pipeline = ImageThumbnailPipeline(
            cache: ImageThumbnailCache(countLimit: 32, totalCostLimit: 16 * 1024 * 1024),
            maxConcurrentDecodes: maxConcurrency,
            decoder: { source, target in
                tracker.enter()
                Thread.sleep(forTimeInterval: 0.03)
                let bitmap = ImageDownsampler.thumbnailBitmap(from: source, maxPixelDimension: CGFloat(target))
                tracker.leave()
                return bitmap
            }
        )

        let contents = (0..<8).map { _ in
            YQImageContent(
                source: .data(sampleData),
                pixelSize: CGSize(width: 200, height: 100),
                contentType: UTType.jpeg.identifier
            )
        }

        let results = await withTaskGroup(of: ImageThumbnailBitmap?.self) { group in
            for content in contents {
                group.addTask {
                    await pipeline.thumbnail(for: content, targetPixelDimension: 120)
                }
            }
            var bitmaps: [ImageThumbnailBitmap?] = []
            for await item in group { bitmaps.append(item) }
            return bitmaps
        }

        XCTAssertEqual(results.compactMap { $0 }.count, 8, "全部排队任务最终都应完成解码")
        XCTAssertLessThanOrEqual(
            tracker.maxObserved,
            maxConcurrency,
            "并发解码数不得超过 maxConcurrentDecodes 上限"
        )
    }

    func testCancellingOneWaiterDoesNotCancelSharedDecodeForOtherWaiter() async throws {
        let data = makeTestImageData(width: 200, height: 100)
        let content = YQImageContent(
            source: .data(data),
            pixelSize: CGSize(width: 200, height: 100),
            contentType: UTType.jpeg.identifier
        )
        let pipeline = ImageThumbnailPipeline(
            cache: ImageThumbnailCache(countLimit: 8, totalCostLimit: 8 * 1024 * 1024),
            maxConcurrentDecodes: 2,
            decoder: { source, target in
                Thread.sleep(forTimeInterval: 0.05)
                return ImageDownsampler.thumbnailBitmap(from: source, maxPixelDimension: CGFloat(target))
            }
        )

        let firstTask = Task { await pipeline.thumbnail(for: content, targetPixelDimension: 120) }
        let secondTask = Task { await pipeline.thumbnail(for: content, targetPixelDimension: 120) }
        try await Task.sleep(nanoseconds: 10_000_000)
        firstTask.cancel()

        let firstResult = await firstTask.value
        let secondResult = await secondTask.value
        XCTAssertNil(firstResult, "已取消的等待者应返回 nil")
        XCTAssertNotNil(secondResult, "仍有其他等待者时，共享解码任务不得被误取消")
        XCTAssertEqual(content.thumbnailBuildCount, 1)
    }

    func testRepeatedDisplayLayoutReusesThumbnail() async throws {
        let data = makeTestImageData(width: 2000, height: 1000)
        let content = YQImageContent(
            source: .data(data),
            pixelSize: CGSize(width: 2000, height: 1000),
            contentType: UTType.jpeg.identifier
        )
        let display = ImageAttachmentView(
            content: content,
            thumbnailMaxPixelDimension: 1024
        )
        display.frame = CGRect(x: 0, y: 0, width: 320, height: 160)
        display.layoutIfNeeded()

        try await waitUntil { content.latestBitmap != nil }
        let buildCount = content.thumbnailBuildCount
        XCTAssertEqual(content.originalDecodeCount, 0)

        for _ in 0..<40 {
            display.setNeedsLayout()
            display.layoutIfNeeded()
        }
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(
            content.thumbnailBuildCount,
            buildCount,
            "同一显示宽度重复布局不能重新生成缩略图"
        )
        XCTAssertEqual(content.originalDecodeCount, 0)
        XCTAssertNotNil(display.layer.contents)
    }

    func testImageBoundsFollowWidthWithoutMutatingAttachment() {
        let content = YQImageContent(
            source: .data(makeTestImageData(width: 400, height: 200)),
            pixelSize: CGSize(width: 400, height: 200),
            contentType: UTType.jpeg.identifier
        )
        let attachment = ImageAttachment(
            content: content,
            thumbnailMaxPixelDimension: 1024
        )
        let originalBounds = attachment.bounds

        let wide = attachment.displayBounds(fittingWidth: 320)
        let narrow = attachment.displayBounds(fittingWidth: 240)

        XCTAssertEqual(wide.width, 320, accuracy: 0.5)
        XCTAssertEqual(wide.height / wide.width, 0.5, accuracy: 0.01)
        XCTAssertEqual(narrow.width, 240, accuracy: 0.5)
        XCTAssertEqual(narrow.height / narrow.width, 0.5, accuracy: 0.01)
        XCTAssertEqual(attachment.bounds, originalBounds, "布局不能回写附件 bounds")
    }

    func testDeleteImageLeavesNoEmptyParagraphCollapse() {
        let session = YQEditorSession()
        session.setDocument(NSAttributedString(string: "前文"))
        session.insertImage(makeTestImage(width: 200, height: 100), at: NSRange(location: 2, length: 0), maxWidth: 320)

        guard let attachmentRange = session.text.string.range(of: "\u{FFFC}") else {
            return XCTFail("应插入图片附件占位符")
        }
        let range = NSRange(attachmentRange, in: session.text.string)
        session.text.replaceCharacters(in: range, with: "")

        XCTAssertFalse(session.text.string.contains("\u{FFFC}"))
        XCTAssertEqual(
            session.text.string.replacingOccurrences(of: "\n\n", with: "\n"),
            "前文\n",
            "删除图片后文字应衔接，且不留附件占位符"
        )
    }
}
