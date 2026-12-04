import XCTest
@testable import NotesRichTextEditor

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
        session.insertImage(
            makeTestImage(width: 400, height: 200),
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
        XCTAssertGreaterThan(attachment.thumbnail.size.width, 0)
        XCTAssertFalse(attachment.originalData.isEmpty, "原图压缩数据必须随 RTFD 保留")
        XCTAssertEqual(attachment.pixelSize, CGSize(width: 400, height: 200))
        XCTAssertEqual(
            attachment.thumbnail.size,
            CGSize(width: 400, height: 200),
            "小于缩略图上限的图片应保持原尺寸，不应被二次压缩"
        )
    }

    func testLargeImageThumbnailIsBoundedForEditorDrawing() throws {
        let session = TextEditingSession(
            theme: EditorTheme(maxImageThumbnailPixelDimension: 1024)
        )
        let source = makeTestImage(width: 1200, height: 900)
        let data = try XCTUnwrap(source.jpegData(compressionQuality: 0.9))
        // 视图路径在 3x 屏上会把预算提升到 1024 上限，这里验证该上限。
        session.insertImage(originalData: data, at: NSRange(location: 0, length: 0), maxWidth: 300)

        let attachment = try XCTUnwrap(
            session.text.attribute(.attachment, at: 0, effectiveRange: nil) as? ImageAttachment
        )
        XCTAssertTrue(attachment.refreshThumbnail(displayWidth: 390, scale: 3))
        let thumbnailLongest = max(
            attachment.thumbnail.size.width,
            attachment.thumbnail.size.height
        ) * attachment.thumbnail.scale
        XCTAssertLessThanOrEqual(thumbnailLongest, 1024.5, "编辑器缩略图长边不得超过主题上限")
        XCTAssertEqual(attachment.thumbnail.size.width / attachment.thumbnail.size.height, 4.0 / 3.0, accuracy: 0.02)
        XCTAssertEqual(attachment.originalData, data, "缩略图不应替换掉原始压缩数据")
    }

    func testRefreshThumbnailSkipsUnchangedTargetSize() throws {
        let session = TextEditingSession(
            theme: EditorTheme(maxImageThumbnailPixelDimension: 1024)
        )
        session.insertImage(
            originalData: makeTestImageData(width: 2000, height: 1000),
            at: NSRange(location: 0, length: 0),
            maxWidth: 200
        )
        let attachment = try XCTUnwrap(
            session.text.attribute(.attachment, at: 0, effectiveRange: nil) as? ImageAttachment
        )
        // 先刷新一次到稳定状态，再验证同一目标不会重复解码。
        XCTAssertTrue(attachment.refreshThumbnail(displayWidth: 200, scale: 3))
        let before = attachment.thumbnail

        XCTAssertFalse(
            attachment.refreshThumbnail(displayWidth: 200, scale: 3),
            "目标尺寸没有变化时必须复用现有缩略图"
        )
        XCTAssertTrue(before === attachment.thumbnail)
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
