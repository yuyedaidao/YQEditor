import XCTest
@testable import NotesRichTextEditor

@MainActor
final class TextEditingSessionTests: XCTestCase {
    private func makeSession(_ string: String, undoManager: UndoManager? = nil) -> TextEditingSession {
        let session = TextEditingSession(undoManager: undoManager)
        session.setDocument(NSAttributedString(string: string))
        return session
    }

    func testParagraphStyleEncodingRoundTripAndFallback() {
        let style = ParagraphStyle(textStyle: .heading, listKind: .numbered, indentLevel: 3)
        XCTAssertEqual(ParagraphStyle(encoded: style.encoded), style)

        let broken = ParagraphStyle(encoded: "unknown|nonsense|x|-")
        XCTAssertEqual(broken.textStyle, .body)
        XCTAssertEqual(broken.listKind, .none)
        XCTAssertEqual(broken.indentLevel, 0)
        XCTAssertNil(broken.checklistState)
    }

    func testSetTextStyleOnlyAffectsTargetParagraph() {
        let session = makeSession("第一段\n第二段\n第三段")
        let secondParagraph = ParagraphEditing.paragraphRange(in: session.text, at: 4)
        session.setTextStyle(.title, in: secondParagraph)

        XCTAssertEqual(session.style(at: 0).textStyle, .body)
        XCTAssertEqual(session.style(at: 4).textStyle, .title)
        XCTAssertEqual(session.style(at: 8).textStyle, .body)
    }

    func testListContinuationKeepsListAndEmptyItemExits() {
        let session = makeSession("条目")
        session.setList(.bulleted, in: NSRange(location: 0, length: 2))
        XCTAssertEqual(session.style(at: 0).listKind, .bulleted)

        let caret = session.insertNewline(at: NSRange(location: 2, length: 0))
        XCTAssertEqual(session.style(at: caret).listKind, .bulleted, "非空列表项换行后应延续列表")

        let exitCaret = session.insertNewline(at: NSRange(location: caret, length: 0))
        XCTAssertEqual(session.style(at: exitCaret).listKind, .none, "空列表项换行应退出列表")
    }

    func testNumberedListSharesOneTextList() {
        let session = makeSession("一\n二\n三")
        session.setList(.numbered, in: NSRange(location: 0, length: session.text.length))

        func textList(at index: Int) -> NSTextList? {
            (session.text.attribute(.paragraphStyle, at: index, effectiveRange: nil) as? NSParagraphStyle)?
                .textLists.first
        }
        guard let first = textList(at: 0), let last = textList(at: 4) else {
            return XCTFail("编号列表应写入 NSTextList")
        }
        XCTAssertTrue(first === last, "连续编号段落必须共享同一个 NSTextList 才能连续编号")
        XCTAssertEqual(first.markerFormat, .decimal)
    }

    func testChecklistToggleAndDecoration() {
        let session = makeSession("买菜")
        session.setList(.checklist, in: NSRange(location: 0, length: 2))

        let style = session.style(at: 0)
        XCTAssertEqual(style.listKind, .checklist)
        XCTAssertEqual(style.checklistState, .unchecked)
        XCTAssertTrue(
            session.text.attribute(.attachment, at: 0, effectiveRange: nil) is ChecklistAttachment,
            "清单段落行首应有圆点附件"
        )

        session.toggleChecklist(in: NSRange(location: 0, length: 1))
        let checked = session.style(at: 0)
        XCTAssertEqual(checked.checklistState, .checked)

        let textRange = NSRange(location: 2, length: 2)
        let strikethrough = session.text.attribute(.strikethroughStyle, at: textRange.location, effectiveRange: nil) as? Int
        XCTAssertEqual(strikethrough, NSUnderlineStyle.single.rawValue, "已勾选项应带删除线")
    }

    func testIndentClampsWithinBounds() {
        let session = makeSession("文字")
        let range = NSRange(location: 0, length: 2)

        for _ in 0..<10 { session.indent(delta: 1, in: range) }
        XCTAssertEqual(session.style(at: 0).indentLevel, ParagraphStyle.maxIndentLevel)

        for _ in 0..<10 { session.indent(delta: -1, in: range) }
        XCTAssertEqual(session.style(at: 0).indentLevel, 0)
    }

    func testUndoRestoresPreviousFormatting() {
        let undoManager = UndoManager()
        let session = makeSession("文字", undoManager: undoManager)

        session.setTextStyle(.heading, in: NSRange(location: 0, length: 2))
        XCTAssertEqual(session.style(at: 0).textStyle, .heading)

        undoManager.undo()
        XCTAssertEqual(session.style(at: 0).textStyle, .body)

        undoManager.redo()
        XCTAssertEqual(session.style(at: 0).textStyle, .heading)
    }

    func testEmphasisOnlyAffectsSelection() {
        let session = makeSession("加粗这部分")
        session.toggleEmphasis(.bold, in: NSRange(location: 0, length: 2))

        XCTAssertTrue(session.hasEmphasis(.bold, in: NSRange(location: 0, length: 2)))
        XCTAssertFalse(session.hasEmphasis(.bold, in: NSRange(location: 2, length: 3)))

        session.toggleEmphasis(.bold, in: NSRange(location: 0, length: 2))
        XCTAssertFalse(session.hasEmphasis(.bold, in: NSRange(location: 0, length: 2)), "再次点击应取消强调")
    }

    func testRTFDRoundTripPreservesParagraphStyle() throws {
        let session = makeSession("标题\n正文")
        session.setTextStyle(.title, in: NSRange(location: 0, length: 2))
        session.setList(.checklist, in: NSRange(location: 0, length: 2))

        let data = try RichTextDocument.data(from: session.text)
        let restored = try RichTextDocument.attributedString(from: data)
        let reloaded = TextEditingSession()
        reloaded.setDocument(restored)

        XCTAssertEqual(reloaded.style(at: 0).textStyle, .title)
        XCTAssertEqual(reloaded.style(at: 0).listKind, .checklist)
    }
}
