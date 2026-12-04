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
        let (view, _) = makeView("文字")
        let attachment = ImageAttachment(
            image: makeTestImage(width: 20, height: 10),
            displayWidth: 20,
            pngData: Data()
        )
        XCTAssertNotNil(attachment.image, "图片必须由 TextKit 原生绘制，否则滚出视口后不再重建，表现为空白占位")
        XCTAssertFalse(view.imageOverlayVisibleForTesting, "没选中图片时不应显示缩放手柄")
    }
}
