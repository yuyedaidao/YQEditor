import XCTest
@testable import NotesRichTextEditor

@MainActor
final class ImageTests: XCTestCase {
    private func makeImage(width: CGFloat, height: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    func testDownsampleCapsLongestSideAndKeepsAspectRatio() {
        let image = makeImage(width: 4000, height: 3000)
        let downsampled = ImageDownsampler.downsampledImage(image, maxPixelDimension: 2048)

        XCTAssertLessThanOrEqual(max(downsampled.size.width, downsampled.size.height), 2048)
        XCTAssertEqual(downsampled.size.width / downsampled.size.height, 4000.0 / 3000.0, accuracy: 0.01)
    }

    func testSmallImageIsUntouched() {
        let image = makeImage(width: 300, height: 200)
        let downsampled = ImageDownsampler.downsampledImage(image, maxPixelDimension: 2048)
        XCTAssertEqual(downsampled.size, image.size)
    }

    func testInsertImageCreatesOwnParagraph() {
        let session = TextEditingSession()
        session.setDocument(NSAttributedString(string: "上面的文字"))

        let caret = session.insertImage(
            makeImage(width: 400, height: 300),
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

    func testImageSurvivesRTFDRoundTrip() throws {
        let session = TextEditingSession()
        session.setDocument(NSAttributedString(string: "说明文字"))
        session.insertImage(
            makeImage(width: 400, height: 200),
            at: NSRange(location: session.text.length, length: 0),
            maxWidth: 320
        )

        let data = try RichTextDocument.data(from: session.text)
        let restored = try RichTextDocument.attributedString(from: data)

        var found: NSTextAttachment?
        restored.enumerateAttribute(.attachment, in: NSRange(location: 0, length: restored.length)) { value, _, _ in
            if let attachment = value as? NSTextAttachment, attachment.image != nil {
                found = attachment
            }
        }
        let attachment = try XCTUnwrap(found, "RTFD 往返后应保留图片附件")
        XCTAssertNotNil(attachment.image)
    }

    func testDeleteImageLeavesNoEmptyParagraphCollapse() {
        let session = TextEditingSession()
        session.setDocument(NSAttributedString(string: "前文"))
        session.insertImage(makeImage(width: 200, height: 100), at: NSRange(location: 2, length: 0), maxWidth: 320)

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
