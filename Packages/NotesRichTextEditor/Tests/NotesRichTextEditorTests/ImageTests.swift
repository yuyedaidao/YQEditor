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
            XCTAssertLessThanOrEqual(attachment.bounds.width, 320)
            XCTAssertEqual(attachment.bounds.height / attachment.bounds.width, 3.0 / 4.0, accuracy: 0.01)
        }
    }

    func testInsertImageWithoutLaidOutWidthStillGetsPositiveBounds() {
        let session = TextEditingSession()
        session.setDocument(NSAttributedString(string: "文字"))

        session.insertImage(makeTestImage(width: 400, height: 200), at: NSRange(location: 2, length: 0), maxWidth: 0)

        let attachment = session.text.attribute(.attachment, at: 3, effectiveRange: nil) as? NSTextAttachment
        XCTAssertGreaterThan(
            attachment?.bounds.width ?? 0,
            0,
            "视图未布局时 maxWidth 为 0，附件宽度不能落到 0 或负数"
        )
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
        XCTAssertGreaterThan(attachment.bitmap.size.width, 0)
        XCTAssertNotNil(attachment.image, "image 必须留空，否则 TextKit 自己画静态图，缩放手柄没有宿主视图")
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

    func testImageHandlesFollowTheAttachmentCharacterRange() {
        let storage = NSMutableAttributedString(string: "前文\n")
        let image = ImageAttachment(
            image: makeTestImage(width: 100, height: 50),
            displayWidth: 100,
            pngData: Data()
        )
        storage.append(NSAttributedString(attachment: image))
        storage.append(NSAttributedString(string: "\n后文"))

        let range = ImageSelection.range(of: image, in: storage)
        XCTAssertEqual(range, NSRange(location: 3, length: 1))

        XCTAssertTrue(ImageSelection.isActive(attachment: range, selection: NSRange(location: 3, length: 1)))
        XCTAssertTrue(
            ImageSelection.isActive(attachment: range, selection: NSRange(location: 3, length: 0)),
            "点选图片后光标落在附件字符上，手柄应出现"
        )
        XCTAssertFalse(
            ImageSelection.isActive(attachment: range, selection: NSRange(location: 2, length: 0)),
            "光标在图片之前不应点亮手柄"
        )
        XCTAssertFalse(
            ImageSelection.isActive(attachment: range, selection: NSRange(location: 0, length: 0)),
            "文档开头的光标不应让所有图片手柄常显"
        )
    }
}
