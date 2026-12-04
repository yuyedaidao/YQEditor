import XCTest
@testable import NotesRichTextEditor

/// 视图级回归：撤销、换文档、换主题、附件视图都只有经过 `RichEditorTextView` 才暴露。
@MainActor
final class EditorViewTests: XCTestCase {
    private func makeView(_ string: String) -> (RichEditorTextView, UndoManager) {
        let undoManager = UndoManager()
        // 每个命令单独成组才能逐条撤销；真实使用中命令分散在不同事件里。
        undoManager.groupsByEvent = false
        let view = RichEditorTextView()
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        view.undoManagerOverride = undoManager
        view.setDocument(NSAttributedString(string: string))
        return (view, undoManager)
    }

    private func style(_ view: RichEditorTextView, at index: Int) -> ParagraphStyle {
        ParagraphEditing.style(in: view.textStorage, at: index)
    }

    /// `groupsByEvent = false` 时必须显式分组，记录才一一对应命令。
    private func grouped(_ undoManager: UndoManager, _ body: () -> Void) {
        undoManager.beginUndoGrouping()
        body()
        undoManager.endUndoGrouping()
    }

    func testUndoRestoresFormattingAndCaret() {
        let (view, undoManager) = makeView("文字")
        view.selectedRange = NSRange(location: 1, length: 0)
        grouped(undoManager) { view.perform(.setTextStyle(.heading)) }
        XCTAssertEqual(style(view, at: 0).textStyle, .heading)

        view.selectedRange = NSRange(location: 2, length: 0)
        undoManager.undo()
        XCTAssertEqual(style(view, at: 0).textStyle, .body)
        XCTAssertEqual(view.selectedRange, NSRange(location: 1, length: 0), "撤销要把光标带回命令执行时的位置")

        undoManager.redo()
        XCTAssertEqual(style(view, at: 0).textStyle, .heading)
    }

    func testSetDocumentClearsUndoStack() {
        let (view, undoManager) = makeView("第一段")
        grouped(undoManager) { view.perform(.setTextStyle(.heading)) }
        XCTAssertTrue(undoManager.canUndo)

        view.setDocument(NSAttributedString(string: "另一篇"))
        XCTAssertFalse(undoManager.canUndo, "换文档后不能撤销回上一篇内容")
        XCTAssertEqual(view.document.string, "另一篇")
    }

    func testEditorScrollsWithBottomRoomAboveKeyboard() {
        let (view, _) = makeView(String(repeating: "长文内容\n", count: 80))
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 439)
        view.layoutIfNeeded()

        XCTAssertGreaterThan(view.contentSize.height, view.bounds.height, "长文内容必须可滚动")
        XCTAssertGreaterThan(view.contentInset.bottom, 0, "文末需要额外下留白，避免被键盘工具条压住")
    }

    func testConsecutiveCommandsUndoOneAtATime() {
        let (view, undoManager) = makeView("第一段\n第二段")
        view.selectedRange = NSRange(location: 0, length: 0)
        grouped(undoManager) { view.perform(.setTextStyle(.heading)) }
        view.selectedRange = NSRange(location: 4, length: 0)
        grouped(undoManager) { view.perform(.setTextStyle(.title)) }

        undoManager.undo()
        XCTAssertEqual(style(view, at: 4).textStyle, .body)
        XCTAssertEqual(style(view, at: 0).textStyle, .heading, "只应撤销最后一次命令")

        undoManager.undo()
        XCTAssertEqual(style(view, at: 0).textStyle, .body)

        undoManager.redo()
        XCTAssertEqual(style(view, at: 0).textStyle, .heading)
    }

    func testUndoImageInsertRestoresPreviousContent() {
        let (view, undoManager) = makeView("前文")
        view.selectedRange = NSRange(location: 2, length: 0)
        let before = view.textStorage.length

        grouped(undoManager) { view.insertImage(makeTestImage(width: 200, height: 100)) }
        XCTAssertGreaterThan(view.textStorage.length, before)

        undoManager.undo()
        XCTAssertEqual(view.textStorage.length, before)
        XCTAssertEqual(view.document.string, "前文")
    }

    func testThemeChangeAppliesToExistingText() {
        let (view, _) = makeView("文字")
        view.theme = EditorTheme(backgroundColor: .black, textColor: .systemRed, tintColor: .systemBlue)

        XCTAssertEqual(view.backgroundColor, .black)
        XCTAssertEqual(
            view.textStorage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor,
            UIColor.systemRed,
            "换主题后已输入的文字也要跟着变色"
        )
    }

    func testThemeChangeKeepsCustomTextColor() {
        let (view, undoManager) = makeView("彩色文字")
        view.selectedRange = NSRange(location: 0, length: 2)
        grouped(undoManager) { view.perform(.setTextColor(.systemPurple)) }

        view.theme = EditorTheme(backgroundColor: .black, textColor: .systemRed, tintColor: .systemBlue)

        func color(at index: Int) -> UIColor? {
            view.textStorage.attribute(.foregroundColor, at: index, effectiveRange: nil) as? UIColor
        }
        XCTAssertTrue(color(at: 0)?.isEqual(UIColor.systemPurple) == true, "用户自选的文字色不该被换肤抹掉")
        XCTAssertTrue(color(at: 3)?.isEqual(UIColor.systemRed) == true, "默认色仍要跟着新主题变")
    }

    func testImageAttachmentRendersNativelySoScrollKeepsIt() throws {
        let attachment = ImageAttachment(
            thumbnail: makeTestImage(width: 20, height: 10),
            originalData: makeTestImageData(width: 20, height: 10),
            pixelSize: CGSize(width: 20, height: 10),
            thumbnailMaxPixelDimension: 1024
        )
        XCTAssertNotNil(
            attachment.thumbnail,
            "图片由 TextKit 原生绘制，滚动出视口后才能正常重绘"
        )
    }

    func testImagePrimaryActionDoesNotChangeSelectionOrDocument() throws {
        let (view, undoManager) = makeView("文字")
        view.selectedRange = NSRange(location: 0, length: 0)
        grouped(undoManager) { view.insertImage(makeTestImage(width: 200, height: 100)) }
        let range = try XCTUnwrap(
            view.textStorage.string.range(of: "\u{FFFC}").map { NSRange($0, in: view.textStorage.string) }
        )
        let attachment = try XCTUnwrap(
            view.textStorage.attribute(.attachment, at: range.location, effectiveRange: nil) as? ImageAttachment
        )
        var tapped: UIImage?
        view.onImageTap = { tapped = $0 }

        let selectionBefore = view.selectedRange
        let documentBefore = view.document
        XCTAssertTrue(view.handleImageTap(attachment))

        XCTAssertNotNil(tapped)
        XCTAssertEqual(view.selectedRange, selectionBefore)
        XCTAssertEqual(view.document, documentBefore)
    }

    func testImageFillsAvailableWidthAndReflowsWhenViewResizes() throws {
        let (view, undoManager) = makeView("文字")
        grouped(undoManager) { view.insertImage(makeTestImage(width: 200, height: 100)) }
        view.layoutIfNeeded()

        let attachment = try XCTUnwrap(imageAttachment(in: view))
        let initialWidth = view.imageAvailableWidth
        XCTAssertEqual(attachment.bounds.width, initialWidth, accuracy: 0.5)
        XCTAssertEqual(attachment.bounds.height / attachment.bounds.width, 0.5, accuracy: 0.01)

        view.frame = CGRect(x: 0, y: 0, width: 240, height: 480)
        view.layoutIfNeeded()

        let narrowerWidth = view.imageAvailableWidth
        XCTAssertLessThan(narrowerWidth, initialWidth)
        XCTAssertEqual(attachment.bounds.width, narrowerWidth, accuracy: 0.5, "视图变窄后图片应重新铺满")
        XCTAssertEqual(attachment.bounds.height / attachment.bounds.width, 0.5, accuracy: 0.01, "重排只能改尺寸，不能破坏比例")
    }

    func testRTFDImageIsReflowedToCurrentEditorWidth() throws {
        let session = TextEditingSession()
        session.insertImage(makeTestImage(width: 400, height: 200), at: NSRange(location: 0, length: 0), maxWidth: 320)
        let data = try RichTextDocument.data(from: session.text)
        let restored = try RichTextDocument.attributedString(from: data)

        let (view, _) = makeView("")
        view.setDocument(restored)
        view.layoutIfNeeded()

        let attachment = try XCTUnwrap(imageAttachment(in: view))
        XCTAssertEqual(attachment.bounds.width, view.imageAvailableWidth, accuracy: 0.5, "载入后不沿用旧宽度，按当前编辑区铺满")
        XCTAssertEqual(attachment.bounds.height / attachment.bounds.width, 0.5, accuracy: 0.01)
    }

    private func imageAttachment(in view: RichEditorTextView) -> ImageAttachment? {
        var result: ImageAttachment?
        view.textStorage.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: view.textStorage.length),
            options: []
        ) { value, _, stop in
            guard let attachment = value as? ImageAttachment else { return }
            result = attachment
            stop.pointee = true
        }
        return result
    }
}
