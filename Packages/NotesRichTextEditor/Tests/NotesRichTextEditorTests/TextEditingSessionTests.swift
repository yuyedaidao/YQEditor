import XCTest
@testable import NotesRichTextEditor

@MainActor
final class TextEditingSessionTests: XCTestCase {
    private func makeSession(_ string: String) -> TextEditingSession {
        let session = TextEditingSession()
        session.setDocument(NSAttributedString(string: string))
        return session
    }

    private func strikethrough(_ text: NSAttributedString, at index: Int) -> Int? {
        guard text.length > index else { return nil }
        return text.attribute(.strikethroughStyle, at: index, effectiveRange: nil) as? Int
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

    func testParagraphRangesIntersectingCaretOnBoundary() {
        let text = NSAttributedString(string: "abc\ndef")

        XCTAssertEqual(
            ParagraphEditing.paragraphRanges(in: text, intersecting: NSRange(location: 4, length: 0)),
            [NSRange(location: 4, length: 3)],
            "光标在第二段首字符时只属于第二段"
        )
        XCTAssertEqual(
            ParagraphEditing.paragraphRanges(in: text, intersecting: NSRange(location: 3, length: 0)),
            [NSRange(location: 0, length: 4)],
            "光标在换行符上属于前一段"
        )
    }

    func testStyleCommandAtParagraphStartOnlyAffectsThatParagraph() {
        let session = makeSession("abc\ndef")
        session.setTextStyle(.heading, in: NSRange(location: 4, length: 0))

        XCTAssertEqual(session.style(at: 0).textStyle, .body, "段首调样式不应波及前一段")
        XCTAssertEqual(session.style(at: 4).textStyle, .heading)
    }

    func testUncheckingChecklistKeepsManualStrikethrough() {
        let session = makeSession("买菜")
        session.setList(.checklist, in: NSRange(location: 0, length: 2))
        let textRange = NSRange(location: 2, length: 2)

        session.toggleEmphasis(.strikethrough, in: textRange)
        session.toggleChecklist(in: NSRange(location: 0, length: 1))
        XCTAssertEqual(strikethrough(session.text, at: textRange.location), NSUnderlineStyle.single.rawValue)

        session.toggleChecklist(in: NSRange(location: 0, length: 1))
        XCTAssertEqual(
            strikethrough(session.text, at: textRange.location),
            NSUnderlineStyle.single.rawValue,
            "取消勾选只能删自己的装饰删除线，不能抹掉用户手写的那条"
        )
        XCTAssertTrue(session.hasEmphasis(.strikethrough, in: textRange))
    }

    func testChecklistDecorationIsNotPersistedAndIsRebuiltOnLoad() throws {
        let session = makeSession("买菜")
        session.setList(.checklist, in: NSRange(location: 0, length: 2))
        session.toggleChecklist(in: NSRange(location: 0, length: 1))
        let textRange = NSRange(location: 2, length: 2)
        XCTAssertEqual(strikethrough(session.text, at: textRange.location), NSUnderlineStyle.single.rawValue)

        let data = try RichTextDocument.data(from: session.text)
        let exported = try RichTextDocument.attributedString(from: data)
        XCTAssertEqual(exported.string, "买菜", "清单圆点是派生显示态，不应写进 RTFD")
        XCTAssertNil(strikethrough(exported, at: 0), "勾选装饰是派生显示态，不应写进 RTFD")

        let reloaded = TextEditingSession()
        reloaded.setDocument(exported)
        XCTAssertEqual(
            reloaded.text.string,
            "\u{FFFC}\t买菜",
            "载入后只重建一个圆点，不能保留导出时的旧圆点"
        )
        XCTAssertEqual(reloaded.style(at: 0).checklistState, .checked)
        XCTAssertEqual(
            strikethrough(reloaded.text, at: textRange.location),
            NSUnderlineStyle.single.rawValue,
            "载入后应按勾选状态重新推导装饰"
        )

        reloaded.toggleChecklist(in: NSRange(location: 0, length: 1))
        XCTAssertNil(strikethrough(reloaded.text, at: textRange.location), "取消勾选应能清掉重新推导出的装饰线")
    }

    func testChecklistMarkerExportKeepsImagesAtParagraphStart() throws {
        let style = ParagraphStyle(textStyle: .body, listKind: .checklist)
        let text = NSMutableAttributedString(
            attachment: makeTestImageAttachment(width: 120, height: 80)
        )
        text.append(NSAttributedString(string: "正文"))
        text.addAttributes(
            [
                RichTextAttribute.paragraphStyle: style.encoded,
                .paragraphStyle: ParagraphEditing.makeParagraphStyle(for: style, theme: .notes)
            ],
            range: NSRange(location: 0, length: text.length)
        )

        let data = try RichTextDocument.data(from: text)
        let restored = try RichTextDocument.attributedString(from: data)
        var foundImage = false
        restored.enumerateAttribute(.attachment, in: NSRange(location: 0, length: restored.length)) { value, _, _ in
            if value is ImageAttachment { foundImage = true }
        }
        XCTAssertTrue(foundImage, "清单段落行首的正文图片不是圆点，导出时不能误删")
    }

    func testRTFDRejectsMismatchedParagraphStyleTable() throws {
        let session = makeSession("标题\n正文")
        let data = try RichTextDocument.data(from: session.text)
        var payload = try XCTUnwrap(
            try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        let styles = try XCTUnwrap(payload["paragraphStyles"] as? [String])
        XCTAssertEqual(styles.count, 2)

        payload["paragraphStyles"] = [styles[0]]
        let tampered = try PropertyListSerialization.data(fromPropertyList: payload, format: .binary, options: 0)
        XCTAssertThrowsError(
            try RichTextDocument.attributedString(from: tampered),
            "样式表与段落数不一致属于文件损坏，不能按序号静默错位"
        )
    }

    // MARK: - 文字颜色

    private func color(_ text: NSAttributedString, at index: Int) -> UIColor? {
        guard text.length > index else { return nil }
        return text.attribute(.foregroundColor, at: index, effectiveRange: nil) as? UIColor
    }

    func testTextColorAppliesToSelectionAndClearsToThemeColor() {
        let session = makeSession("彩色文字")
        session.setTextColor(.systemPurple, in: NSRange(location: 0, length: 2))

        XCTAssertTrue(color(session.text, at: 0)?.isEqual(UIColor.systemPurple) == true)
        XCTAssertFalse(color(session.text, at: 3)?.isEqual(UIColor.systemPurple) == true, "选区外不该变色")

        session.setTextColor(nil, in: NSRange(location: 0, length: 2))
        XCTAssertTrue(
            color(session.text, at: 0)?.isEqual(session.theme.textColor) == true,
            "传 nil 表示回到主题默认色"
        )
    }

    func testRTFDRoundTripPreservesCustomTextColor() throws {
        let session = makeSession("彩色")
        session.setTextColor(.systemTeal, in: NSRange(location: 0, length: 2))

        let restored = try RichTextDocument.attributedString(from: try RichTextDocument.data(from: session.text))
        let reloaded = TextEditingSession()
        reloaded.setDocument(restored)

        XCTAssertTrue(color(reloaded.text, at: 0)?.isEqual(UIColor.systemTeal) == true, "自定义色必须经 RTFD 往返不丢")
    }

    func testChecklistCheckAndUncheckKeepsCustomTextColor() {
        let session = makeSession("买菜")
        session.setList(.checklist, in: NSRange(location: 0, length: 2))
        session.setTextColor(.systemPurple, in: NSRange(location: 0, length: session.text.length))

        session.toggleChecklist(in: NSRange(location: 0, length: 1))
        XCTAssertEqual(session.style(at: 0).checklistState, .checked)
        XCTAssertTrue(
            color(session.text, at: 2)?.isEqual(UIColor.systemPurple) == true,
            "勾选只该加删除线，不该把自选文字色染成次要色"
        )

        session.toggleChecklist(in: NSRange(location: 0, length: 1))
        XCTAssertEqual(session.style(at: 0).checklistState, .unchecked)
        XCTAssertTrue(
            color(session.text, at: 2)?.isEqual(UIColor.systemPurple) == true,
            "取消勾选同样不能抹掉自选文字色"
        )
    }

    func testChecklistDecorationStillRecolorsThemeText() {
        let session = makeSession("买菜")
        session.setList(.checklist, in: NSRange(location: 0, length: 2))

        session.toggleChecklist(in: NSRange(location: 0, length: 1))
        XCTAssertTrue(
            color(session.text, at: 2)?.isEqual(session.theme.secondaryTextColor) == true,
            "未自选颜色时，勾选仍应染色"
        )
    }
}
