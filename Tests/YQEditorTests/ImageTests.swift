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
        let session = TextEditingSession()
        session.setDocument(NSAttributedString(string: "上面的文字"))

        let caret = session.insertImage(
            makeTestImage(width: 400, height: 300),
            at: NSRange(location: session.text.length, length: 0),
            maxWidth: 320
        )

        XCTAssertGreaterThan(caret, 0)
        let paragraphs = ParagraphEditing.paragraphRanges(in: session.text)
        let imageParagraph = paragraphs.first { paragraph in
            guard paragraph.length > 0 else { return false }
            return session.text.attribute(.attachment, at: paragraph.location, effectiveRange: nil) is ImageAttachment
        }
        XCTAssertNotNil(imageParagraph, "图片应独占一个段落")
        if let attachment = session.text.attribute(.attachment, at: imageParagraph!.location, effectiveRange: nil) as? NSTextAttachment {
            XCTAssertEqual(attachment.bounds.width, 320, accuracy: 0.5, "图片应铺满传入的可用宽度")
            XCTAssertEqual(attachment.bounds.height / attachment.bounds.width, 3.0 / 4.0, accuracy: 0.01)
        }
    }

    func testSmallImageStillUsesFullAvailableWidth() throws {
        let session = TextEditingSession()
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
        let session = TextEditingSession()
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

    func testImageSurvivesRTFDRoundTrip() throws {
        let session = TextEditingSession()
        session.setDocument(NSAttributedString(string: "说明文字"))
        let originalData = makeTestImageData(width: 400, height: 200)
        session.insertImage(
            originalData: originalData,
            at: NSRange(location: session.text.length, length: 0),
            maxWidth: 320
        )

        let data = try RichTextDocument.data(from: session.text)
        let restored = try RichTextDocument.attributedString(from: data)

        var found: ImageAttachment?
        restored.enumerateAttribute(.attachment, in: NSRange(location: 0, length: restored.length)) { value, _, _ in
            if let attachment = value as? ImageAttachment {
                found = attachment
            }
        }
        let attachment = try XCTUnwrap(found, "RTFD 往返后应保留图片附件")
        XCTAssertNil(attachment.thumbnail, "还原文档时不应同步解码或生成缩略图")
        XCTAssertEqual(attachment.originalData, originalData, "原图压缩数据必须随 RTFD 保留")
        XCTAssertEqual(attachment.pixelSize, CGSize(width: 400, height: 200))
    }

    func testLargeImageThumbnailIsBoundedAndDoesNotDecodeOriginal() async throws {
        let data = makeTestImageData(width: 1200, height: 900)
        let content = ImageAttachmentContent(
            originalData: data,
            pixelSize: CGSize(width: 1200, height: 900),
            contentType: "public.jpeg"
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
        XCTAssertEqual(content.originalData, data, "缩略图不应替换掉原始压缩数据")
    }

    func testConcurrentThumbnailRequestsShareOneDecode() async throws {
        let data = makeTestImageData(width: 2000, height: 1000)
        let content = ImageAttachmentContent(
            originalData: data,
            pixelSize: CGSize(width: 2000, height: 1000),
            contentType: "public.jpeg"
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

    func testRepeatedDisplayLayoutReusesThumbnail() async throws {
        let data = makeTestImageData(width: 2000, height: 1000)
        let content = ImageAttachmentContent(
            originalData: data,
            pixelSize: CGSize(width: 2000, height: 1000),
            contentType: "public.jpeg"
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
        let content = ImageAttachmentContent(
            originalData: makeTestImageData(width: 400, height: 200),
            pixelSize: CGSize(width: 400, height: 200),
            contentType: "public.jpeg"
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
        let session = TextEditingSession()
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
