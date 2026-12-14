import XCTest
@testable import YQEditor

@MainActor
final class TextEditingSessionTests: XCTestCase {
    private func makeSession(_ string: String) -> YQEditorSession {
        let session = YQEditorSession()
        session.setDocument(NSAttributedString(string: string))
        return session
    }

    private func strikethrough(_ text: NSAttributedString, at index: Int) -> Int? {
        guard text.length > index else { return nil }
        return text.attribute(.strikethroughStyle, at: index, effectiveRange: nil) as? Int
    }

    func testParagraphStyleEncodingRoundTripAndFallback() {
        let style = YQParagraphStyle(textStyle: .heading, listKind: .numbered, indentLevel: 3)
        XCTAssertEqual(YQParagraphStyle(encoded: style.encoded), style)

        let broken = YQParagraphStyle(encoded: "unknown|nonsense|x|-")
        XCTAssertEqual(broken.textStyle, .body)
        XCTAssertEqual(broken.listKind, .none)
        XCTAssertEqual(broken.indentLevel, 0)
        XCTAssertNil(broken.checklistState)
    }

    func testSetTextStyleOnlyAffectsTargetParagraph() {
        let session = makeSession("第一段\n第二段\n第三段")
        let secondParagraph = YQParagraphEditing.paragraphRange(in: session.text, at: 4)
        session.setTextStyle(.title, in: secondParagraph)

        XCTAssertEqual(session.style(at: 0).textStyle, .body)
        XCTAssertEqual(session.style(at: 4).textStyle, .title)
        XCTAssertEqual(session.style(at: 8).textStyle, .body)
    }

    func testListContinuationKeepsListAndEmptyItemExits() {
        let session = makeSession("条目")
        session.setList(.bulleted, in: NSRange(location: 0, length: 2))
        XCTAssertEqual(session.style(at: 0).listKind, .bulleted)
        XCTAssertEqual(session.text.string, "•\t条目")

        let caret = session.insertNewline(at: NSRange(location: session.text.length, length: 0))
        XCTAssertEqual(session.style(at: caret).listKind, .bulleted, "非空列表项换行后应延续列表")
        XCTAssertEqual(session.text.string, "•\t条目\n•\t", "新行应立即显示显式项目符号前缀")
        XCTAssertEqual(caret, session.text.length, "光标应直接落在项目符号与制表符之后")

        let exitCaret = session.insertNewline(at: NSRange(location: caret, length: 0))
        XCTAssertEqual(session.style(at: exitCaret).listKind, .none, "空列表项换行应退出列表")
        XCTAssertEqual(session.text.string, "•\t条目\n", "空列表项退出后应彻底清除残留黑点且不多插空行")
        XCTAssertEqual(exitCaret, session.text.length)
    }

    func testNumberedListGeneratesSequentialExplicitPrefixes() {
        let session = makeSession("一\n二\n三")
        session.setList(.numbered, in: NSRange(location: 0, length: session.text.length))

        XCTAssertEqual(session.text.string, "1.\t一\n2.\t二\n3.\t三", "连续编号段落必须显式生成 1. 2. 3. 前缀")
        let paragraphs = YQParagraphEditing.paragraphRanges(in: session.text)
        XCTAssertEqual(paragraphs.count, 3)
        for paragraph in paragraphs {
            XCTAssertEqual(session.style(at: paragraph.location).listKind, .numbered)
            XCTAssertEqual(YQParagraphEditing.listMarkerLength(in: session.text, paragraph: paragraph), 3)
        }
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

        for _ in 0 ..< 10 {
            session.indent(delta: 1, in: range)
        }
        XCTAssertEqual(session.style(at: 0).indentLevel, YQParagraphStyle.maxIndentLevel)

        for _ in 0 ..< 10 {
            session.indent(delta: -1, in: range)
        }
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

        let data = try YQEditorDocument.data(from: session.text)
        let restored = try YQEditorDocument.attributedString(from: data)
        let reloaded = YQEditorSession()
        reloaded.setDocument(restored)

        XCTAssertEqual(reloaded.style(at: 0).textStyle, .title)
        XCTAssertEqual(reloaded.style(at: 0).listKind, .checklist)
    }

    func testParagraphRangesIntersectingCaretOnBoundary() {
        let text = NSAttributedString(string: "abc\ndef")

        XCTAssertEqual(
            YQParagraphEditing.paragraphRanges(in: text, intersecting: NSRange(location: 4, length: 0)),
            [NSRange(location: 4, length: 3)],
            "光标在第二段首字符时只属于第二段"
        )
        XCTAssertEqual(
            YQParagraphEditing.paragraphRanges(in: text, intersecting: NSRange(location: 3, length: 0)),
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

        let data = try YQEditorDocument.data(from: session.text)
        let exported = try YQEditorDocument.attributedString(from: data)
        XCTAssertEqual(exported.string, "买菜", "清单圆点是派生显示态，不应写进 RTFD")
        XCTAssertNil(strikethrough(exported, at: 0), "勾选装饰是派生显示态，不应写进 RTFD")

        let reloaded = YQEditorSession()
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
        let style = YQParagraphStyle(textStyle: .body, listKind: .checklist)
        let text = NSMutableAttributedString(
            attachment: makeTestImageAttachment(width: 120, height: 80)
        )
        text.append(NSAttributedString(string: "正文"))
        text.addAttributes(
            [
                YQTextAttribute.paragraphStyle: style.encoded,
                .paragraphStyle: YQParagraphEditing.makeParagraphStyle(for: style, theme: .notes),
            ],
            range: NSRange(location: 0, length: text.length)
        )

        let data = try YQEditorDocument.data(from: text)
        let restored = try YQEditorDocument.attributedString(from: data)
        var foundImage = false
        restored.enumerateAttribute(.attachment, in: NSRange(location: 0, length: restored.length)) { value, _, _ in
            if value is ImageAttachment {
                foundImage = true
            }
        }
        XCTAssertTrue(foundImage, "清单段落行首的正文图片不是圆点，导出时不能误删")
    }

    func testRTFDRejectsMismatchedParagraphStyleTable() throws {
        let session = makeSession("标题\n正文")
        let data = try YQEditorDocument.data(from: session.text)
        var payload = try XCTUnwrap(
            try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        let styles = try XCTUnwrap(payload["paragraphStyles"] as? [String])
        XCTAssertEqual(styles.count, 2)

        payload["paragraphStyles"] = [styles[0]]
        let tampered = try PropertyListSerialization.data(fromPropertyList: payload, format: .binary, options: 0)
        XCTAssertThrowsError(
            try YQEditorDocument.attributedString(from: tampered),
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

        let restored = try YQEditorDocument.attributedString(from: YQEditorDocument.data(from: session.text))
        let reloaded = YQEditorSession()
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

    // MARK: - 阶段二：列表回车、标题回落、清单退出与容错

    func testNumberedListNewlineGeneratesSequentialExplicitMarkersAcrossConsecutiveLines() {
        let session = makeSession("一")
        session.setList(.numbered, in: NSRange(location: 0, length: 1))
        XCTAssertEqual(session.text.string, "1.\t一")

        let secondCaret = session.insertNewline(at: NSRange(location: session.text.length, length: 0))
        XCTAssertEqual(session.text.string, "1.\t一\n2.\t")
        session.text.insert(
            NSAttributedString(string: "二", attributes: session.text.attributes(at: secondCaret - 1, effectiveRange: nil)),
            at: secondCaret
        )

        let thirdCaret = session.insertNewline(at: NSRange(location: session.text.length, length: 0))
        XCTAssertEqual(session.text.string, "1.\t一\n2.\t二\n3.\t")
        session.text.insert(
            NSAttributedString(string: "三", attributes: session.text.attributes(at: thirdCaret - 1, effectiveRange: nil)),
            at: thirdCaret
        )

        XCTAssertEqual(session.text.string, "1.\t一\n2.\t二\n3.\t三", "编号列表连续回车必须立即生成 1. 2. 3. 显式编号")
    }

    func testEmptyIndentedListItemOutdentsBeforeExitingOnNewline() {
        let session = makeSession("条目")
        session.setList(.checklist, in: NSRange(location: 0, length: 2))
        session.indent(delta: 2, in: NSRange(location: 0, length: 2))

        // 非空项末尾回车，生成 2 级缩进的新空清单项。
        let caret1 = session.insertNewline(at: NSRange(location: session.text.length, length: 0))
        XCTAssertEqual(session.style(at: caret1).listKind, .checklist)
        XCTAssertEqual(session.style(at: caret1).indentLevel, 2)
        let lengthBeforeExit = session.text.length

        // 第 1 次空项回车：缩进 2 -> 1，不额外插入换行。
        let caret2 = session.insertNewline(at: NSRange(location: caret1, length: 0))
        XCTAssertEqual(session.style(at: caret2).listKind, .checklist)
        XCTAssertEqual(session.style(at: caret2).indentLevel, 1)
        XCTAssertEqual(session.text.length, lengthBeforeExit)

        // 第 2 次空项回车：缩进 1 -> 0。
        let caret3 = session.insertNewline(at: NSRange(location: caret2, length: 0))
        XCTAssertEqual(session.style(at: caret3).listKind, .checklist)
        XCTAssertEqual(session.style(at: caret3).indentLevel, 0)

        // 第 3 次空项回车：0 级缩进彻底退出列表并移除圆点，不额外插入空行。
        let caret4 = session.insertNewline(at: NSRange(location: caret3, length: 0))
        XCTAssertEqual(session.style(at: caret4).listKind, .none)
        XCTAssertEqual(session.text.string, "\u{FFFC}\t条目\n", "空清单项退出应移除自身圆点，不留多余空行")
    }

    func testTitleNewlineAtEndFallsBackToBodyWhileMidParagraphSplitKeepsTitle() {
        for headingStyle in [YQParagraphStyle.TextStyle.title, .heading, .subheading] {
            let session = makeSession("标题文字")
            session.setTextStyle(headingStyle, in: NSRange(location: 0, length: 4))

            let endCaret = session.insertNewline(at: NSRange(location: 4, length: 0))
            XCTAssertEqual(session.style(at: 0).textStyle, headingStyle, "原段落应保持 \(headingStyle)")
            XCTAssertEqual(session.style(at: endCaret).textStyle, .body, "\(headingStyle) 行尾回车新段落应回落为正文")

            let midSession = makeSession("标题文字")
            midSession.setTextStyle(headingStyle, in: NSRange(location: 0, length: 4))
            let midCaret = midSession.insertNewline(at: NSRange(location: 2, length: 0))
            XCTAssertEqual(midSession.style(at: 0).textStyle, headingStyle)
            XCTAssertEqual(midSession.style(at: midCaret).textStyle, headingStyle, "段落中间拆分应保留原样式")
        }
    }

    func testCheckedChecklistSplitClearsDerivedStrikethroughOnNewItem() {
        let session = makeSession("买菜做饭")
        session.setList(.checklist, in: NSRange(location: 0, length: 4))
        session.toggleChecklist(in: NSRange(location: 0, length: 1))

        // 在「买菜」与「做饭」中间按回车拆分。
        let newCaret = session.insertNewline(at: NSRange(location: 4, length: 0))
        XCTAssertEqual(session.style(at: newCaret).listKind, .checklist)
        XCTAssertEqual(session.style(at: newCaret).checklistState, .unchecked)
        XCTAssertNil(strikethrough(session.text, at: newCaret), "拆分出的新未勾选项不得残留旧段的派生删除线")
    }

    func testExitChecklistRemovesMarkerAndKeepsText() {
        let session = makeSession("买菜")
        session.setList(.checklist, in: NSRange(location: 0, length: 2))
        session.toggleChecklist(in: NSRange(location: 0, length: 1))

        let caret = session.exitChecklist(in: NSRange(location: 2, length: 0))
        XCTAssertEqual(caret, 0)
        XCTAssertEqual(session.text.string, "买菜", "退出清单应移除圆点与制表符并保留正文")
        XCTAssertEqual(session.style(at: 0).listKind, .none)
        XCTAssertNil(strikethrough(session.text, at: 0), "退出清单后应清除派生删除线")
    }

    func testNoOpCommandsDoNotProduceUndoEdit() {
        let session = makeSession("正文")
        // 首次应用 .body 会补齐字体属性；再次设置相同样式才是真正的无变更操作。
        session.setTextStyle(.body, in: NSRange(location: 0, length: 2))
        session.setTextStyle(.body, in: NSRange(location: 0, length: 2))
        XCTAssertNil(session.lastEdit, "重复设置相同样式不应产生空撤销记录")

        session.indent(delta: -1, in: NSRange(location: 0, length: 2))
        XCTAssertNil(session.lastEdit, "已在 0 级缩进继续减少缩进不应产生空撤销记录")
    }

    func testRTFDRejectsFutureVersionAndToleratesTrailingEmptyParagraph() throws {
        let session = makeSession("标题\n正文")
        let data = try YQEditorDocument.data(from: session.text)
        var payload = try XCTUnwrap(
            try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )

        // 未来主版本应安全拒绝。
        var futurePayload = payload
        futurePayload["version"] = 99
        let futureData = try PropertyListSerialization.data(fromPropertyList: futurePayload, format: .binary, options: 0)
        XCTAssertThrowsError(try YQEditorDocument.attributedString(from: futureData))

        // 模拟 RTFD 末尾多出一个空段落时的保守对齐：原样式表 2 段，文本末尾补 \n 后切出 3 段（末段为空）。
        let sessionWithTrailingNewline = makeSession("标题\n正文\n")
        let trailingData = try YQEditorDocument.data(from: sessionWithTrailingNewline.text)
        var trailingPayload = try XCTUnwrap(
            try PropertyListSerialization.propertyList(from: trailingData, format: nil) as? [String: Any]
        )
        let originalStyles = try XCTUnwrap(trailingPayload["paragraphStyles"] as? [String])
        XCTAssertEqual(originalStyles.count, 3)
        trailingPayload["paragraphStyles"] = Array(originalStyles.prefix(2))
        let toleratedData = try PropertyListSerialization.data(fromPropertyList: trailingPayload, format: .binary, options: 0)
        let restored = try YQEditorDocument.attributedString(from: toleratedData)
        XCTAssertEqual(YQParagraphEditing.style(in: restored, at: 0).textStyle, .body)
    }

    func testSessionReadOnlySnapshotIsolatesInternalStorageAndGuardsBounds() {
        let session = makeSession("只读快照")
        let snapshot = session.attributedText
        XCTAssertEqual(session.length, 4)
        XCTAssertEqual(session.string, "只读快照")
        XCTAssertNil(session.attribute(.font, at: -1))
        XCTAssertNil(session.attribute(.font, at: 100))

        // 外部修改后不会反向污染 session 内部存储，反之亦然。
        let externalMutable = NSMutableAttributedString(attributedString: snapshot)
        externalMutable.append(NSAttributedString(string: "外部篡改"))
        XCTAssertEqual(session.string, "只读快照")

        session.setTextStyle(.title, in: NSRange(location: 0, length: 4))
        XCTAssertNotEqual(snapshot, session.attributedText, "快照必须是不可变副本")
    }

    func testSwitchingFromTitleToBodyResetsWeightToRegularWhileKeepingItalicAndUnderline() {
        let session = makeSession("大标题")
        let full = NSRange(location: 0, length: 3)
        session.setTextStyle(.title, in: full)
        session.toggleEmphasis(.italic, in: full)
        session.toggleEmphasis(.underline, in: full)
        XCTAssertTrue(session.hasEmphasis(.bold, in: full), "标题默认字重为半粗体")

        session.setTextStyle(.body, in: full)
        XCTAssertEqual(session.style(at: 0).textStyle, .body)
        XCTAssertFalse(session.hasEmphasis(.bold, in: full), "从标题切回正文应恢复常规细体，不得残留粗体")
        XCTAssertTrue(session.hasEmphasis(.italic, in: full), "切换样式时应保留斜体")
        XCTAssertTrue(session.hasEmphasis(.underline, in: full), "切换样式时应保留下划线")
    }

    func testTogglingBoldOffOnTitleProducesNonBoldTitleFont() throws {
        let session = makeSession("标题文字")
        let full = NSRange(location: 0, length: 4)
        session.setTextStyle(.title, in: full)
        XCTAssertTrue(session.hasEmphasis(.bold, in: full))

        session.toggleEmphasis(.bold, in: full)
        XCTAssertFalse(session.hasEmphasis(.bold, in: full), "在标题下点击加粗应可将标题改为非粗体")
        let font = try XCTUnwrap(session.attribute(.font, at: 0) as? UIFont)
        XCTAssertGreaterThanOrEqual(font.pointSize, 27, "取消粗体后应保持标题字号")
    }

    func testNormalizeDoesNotOverwriteTrailingEmptyParagraphStyle() {
        let session = makeSession("第一段\n")
        session.setList(.checklist, in: NSRange(location: 0, length: 3))
        XCTAssertEqual(session.style(at: session.length).listKind, .none)

        session.normalize()
        XCTAssertEqual(session.style(at: 0).listKind, .checklist)
        XCTAssertEqual(session.style(at: session.length).listKind, .none, "normalize 不得把上一段样式污染到文末空段")
    }

    // MARK: - 显式列表前缀、层级编号与 RTFD 往返

    func testEmptyDocumentSetBulletedDashedNumberedInsertsVisiblePrefixImmediately() {
        let cases: [(YQParagraphStyle.ListKind, String)] = [
            (.bulleted, "•\t"),
            (.dashed, "–\t"),
            (.numbered, "1.\t"),
            (.checklist, "\u{FFFC}\t"),
        ]
        for (kind, expectedPrefix) in cases {
            let session = makeSession("")
            session.setList(kind, in: NSRange(location: 0, length: 0))
            XCTAssertEqual(session.text.string, expectedPrefix, "空文档点 \(kind) 应立即渲染可见前缀")
            XCTAssertEqual(session.style(at: 0).listKind, kind)
            XCTAssertEqual(
                YQParagraphEditing.listMarkerLength(in: session.text, paragraph: NSRange(location: 0, length: session.text.length)),
                (expectedPrefix as NSString).length
            )

            // 再次点击同类列表应取消并恢复为空文档。
            session.setList(kind, in: NSRange(location: session.text.length, length: 0))
            XCTAssertEqual(session.text.string, "", "空列表项再次点击同类列表应彻底清空前缀")
            XCTAssertEqual(session.style(at: 0).listKind, .none)
        }
    }

    func testNumberedListHierarchicalRenumberingAcrossIndentLevelsAndDeletion() {
        let session = makeSession("一\n子A\n子B\n二")
        session.setList(.numbered, in: NSRange(location: 0, length: session.text.length))
        XCTAssertEqual(session.text.string, "1.\t一\n2.\t子A\n3.\t子B\n4.\t二")

        // 将第 2、3 段缩进一层：应自动按缩进层级独立重编号为 1.、2.，且第 4 段自动回落为 2.。
        let paragraphs = YQParagraphEditing.paragraphRanges(in: session.text)
        let subRange = NSUnionRange(paragraphs[1], paragraphs[2])
        session.indent(delta: 1, in: subRange)
        XCTAssertEqual(
            session.text.string,
            "1.\t一\n1.\t子A\n2.\t子B\n2.\t二",
            "缩进子项应从 1. 独立编号，外层后续项应自动重排为 2."
        )

        // 对子项 B 退出列表（退格）：先退缩进一层（变成外层 2.），原第 4 段变成 3.。
        let refreshed = YQParagraphEditing.paragraphRanges(in: session.text)
        let caretAfterOutdent = session.handleListPrefixBackspace(in: NSRange(location: refreshed[2].location, length: 1))
        XCTAssertEqual(session.text.string, "1.\t一\n1.\t子A\n2.\t子B\n3.\t二")
        XCTAssertEqual(session.style(at: caretAfterOutdent).indentLevel, 0)

        // 0 级缩进再次在前缀处退格：退出编号列表并保留正文「子B」，后段「二」自动从 1. 重新开始。
        let refreshed2 = YQParagraphEditing.paragraphRanges(in: session.text)
        let caretAfterExit = session.handleListPrefixBackspace(in: NSRange(location: refreshed2[2].location, length: 1))
        XCTAssertEqual(session.text.string, "1.\t一\n1.\t子A\n子B\n1.\t二")
        XCTAssertEqual(session.style(at: caretAfterExit).listKind, .none)
    }

    func testRTFDRoundTripStripsAndRebuildsExplicitListMarkersWithoutDuplication() throws {
        let session = makeSession("项目一\n短横二\n编号三\n编号四")
        let p0 = YQParagraphEditing.paragraphRanges(in: session.text)
        session.setList(.bulleted, in: p0[0])
        let p1 = YQParagraphEditing.paragraphRanges(in: session.text)
        session.setList(.dashed, in: p1[1])
        let p2 = YQParagraphEditing.paragraphRanges(in: session.text)
        session.setList(.numbered, in: NSUnionRange(p2[2], p2[3]))
        XCTAssertEqual(session.text.string, "•\t项目一\n–\t短横二\n1.\t编号三\n2.\t编号四")

        let data = try YQEditorDocument.data(from: session.text)
        let exported = try YQEditorDocument.attributedString(from: data)
        XCTAssertEqual(exported.string, "项目一\n短横二\n编号三\n编号四", "RTFD 导出时必须剥离派生列表前缀")

        let reloaded = YQEditorSession()
        reloaded.setDocument(exported)
        XCTAssertEqual(
            reloaded.text.string,
            "•\t项目一\n–\t短横二\n1.\t编号三\n2.\t编号四",
            "RTFD 载入后必须精准重建所有列表前缀，不能重复叠加"
        )
    }

    func testFiveColorHighlightAppliesNativeTextKit2AttributesAndCoexistsWithCustomTextColor() {
        let session = makeSession("荧光笔效果")
        session.setList(.bulleted, in: NSRange(location: 0, length: 5))
        let full = NSRange(location: 0, length: session.text.length)

        // 先设自定义文字颜色（仅作用于正文，跳过 "•\t"）。
        session.setTextColor(.systemRed, in: full)
        // 再套用紫色荧光笔。
        session.setHighlight(.purple, in: full)

        XCTAssertNil(session.attribute(.textHighlightStyle, at: 0), "列表前缀不得被荧光笔染色")
        XCTAssertEqual(
            session.attribute(.textHighlightStyle, at: 2) as? NSAttributedString.TextHighlightStyle,
            .default
        )
        XCTAssertEqual(
            session.attribute(.textHighlightColorScheme, at: 2) as? NSAttributedString.TextHighlightColorScheme,
            .purple
        )
        XCTAssertNil(session.attribute(.backgroundColor, at: 2), "原生荧光笔不得再写死固定 backgroundColor")
        XCTAssertEqual(session.highlightColor(in: full), .purple)
        XCTAssertTrue(session.hasEmphasis(.highlight, in: full))
        XCTAssertTrue(color(session.text, at: 2)?.isEqual(UIColor.systemRed) == true, "荧光笔不得抹除用户自定义文字颜色")

        // 切换为薄荷色，再清除荧光笔：自定义文字颜色应全程无损保留。
        session.setHighlight(.mint, in: full)
        XCTAssertEqual(session.highlightColor(in: full), .mint)

        session.setHighlight(nil, in: full)
        XCTAssertNil(session.highlightColor(in: full))
        XCTAssertFalse(session.hasEmphasis(.highlight, in: full))
        XCTAssertTrue(color(session.text, at: 2)?.isEqual(UIColor.systemRed) == true, "取消荧光笔后自定义文字颜色必须无损保留")
    }

    func testRTFDRoundTripPreservesFiveColorHighlightAndCustomTextColor() throws {
        let session = makeSession("紫粉橙绿蓝")
        let colors = YQHighlightColor.allCases
        for (index, highlightColor) in colors.enumerated() {
            session.setHighlight(highlightColor, in: NSRange(location: index, length: 1))
        }
        session.setTextColor(.systemTeal, in: NSRange(location: 0, length: 1))

        let data = try YQEditorDocument.data(from: session.text)
        let restored = try YQEditorDocument.attributedString(from: data)
        let reloaded = YQEditorSession()
        reloaded.setDocument(restored)

        for (index, expectedColor) in colors.enumerated() {
            XCTAssertEqual(
                reloaded.highlightColor(in: NSRange(location: index, length: 1)),
                expectedColor,
                "第 \(index) 字的 \(expectedColor) 荧光笔必须经 RTFD 往返无损还原"
            )
        }
        XCTAssertTrue(color(reloaded.text, at: 0)?.isEqual(UIColor.systemTeal) == true, "RTFD 往返应同时保留自定义文字颜色")
    }

    func testBulletedTripleNewlineThenNumberedCreatesSingleItemWithoutPollutingBlankLine() {
        let session = makeSession("内容")
        session.setList(.bulleted, in: NSRange(location: 0, length: 2))
        XCTAssertEqual(session.text.string, "•\t内容")

        // 第 1 次回车：延续项目符号列表。
        let caret1 = session.insertNewline(at: NSRange(location: session.text.length, length: 0))
        XCTAssertEqual(session.text.string, "•\t内容\n•\t")

        // 第 2 次回车：取消项目符号，停在第 2 段文末空段。
        let caret2 = session.insertNewline(at: NSRange(location: caret1, length: 0))
        XCTAssertEqual(session.text.string, "•\t内容\n")
        XCTAssertEqual(session.style(at: caret2).listKind, .none)

        // 第 3 次回车：插入空白行，停在第 3 段文末空段。
        let caret3 = session.insertNewline(at: NSRange(location: caret2, length: 0))
        XCTAssertEqual(session.text.string, "•\t内容\n\n")
        XCTAssertEqual(session.style(at: caret3).listKind, .none)

        // 第 3 段选中编号：只能出现 1.\t，绝不能污染第 2 段空白行生成 1. 和 2.。
        session.setList(.numbered, in: NSRange(location: caret3, length: 0))
        XCTAssertEqual(
            session.text.string,
            "•\t内容\n\n1.\t",
            "三次回车后选中编号必须只在当前行生成 1.，不得把上一行空白行误染成编号列表"
        )
        let paragraphs = YQParagraphEditing.paragraphRanges(in: session.text)
        XCTAssertEqual(paragraphs.count, 3)
        XCTAssertEqual(session.style(at: paragraphs[0].location).listKind, .bulleted)
        XCTAssertEqual(session.style(at: paragraphs[1].location).listKind, .none)
        XCTAssertEqual(session.style(at: paragraphs[2].location).listKind, .numbered)
    }

    func testTrailingEmptyLineAfterBlankLineFormatsIndependentlyForAllListsAndTitle() {
        for listKind in [YQParagraphStyle.ListKind.bulleted, .dashed, .numbered, .checklist] {
            let session = makeSession("正文\n\n")
            let blankLineLocation = 3
            let trailingEmptyLocation = session.text.length

            session.setList(listKind, in: NSRange(location: trailingEmptyLocation, length: 0))
            XCTAssertEqual(
                session.style(at: blankLineLocation).listKind,
                .none,
                "连续空行末尾切为 \(listKind) 不得污染上一行空白行"
            )
            XCTAssertEqual(session.style(at: trailingEmptyLocation).listKind, listKind)
        }

        // 连续空行末尾切标题与缩进同样不得污染上一行空白行。
        let titleSession = makeSession("正文\n\n")
        let end = titleSession.text.length
        titleSession.setTextStyle(.title, in: NSRange(location: end, length: 0))
        titleSession.indent(delta: 2, in: NSRange(location: end, length: 0))
        XCTAssertEqual(titleSession.style(at: end).textStyle, .title)
        XCTAssertEqual(titleSession.style(at: end).indentLevel, 2)
        XCTAssertEqual(titleSession.style(at: 3).textStyle, .body, "上一行空白行不得被污染为标题")
        XCTAssertEqual(titleSession.style(at: 3).indentLevel, 0, "上一行空白行不得被污染缩进")
    }
}
