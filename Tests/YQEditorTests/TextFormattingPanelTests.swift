import XCTest
@testable import YQEditor

/// 系统格式面板的翻译层：`ChangeValue` 在测试里可直接构造，映射不当会让面板按钮全部失效。
@MainActor
final class TextFormattingPanelTests: XCTestCase {
    private func makePanel() -> TextFormattingPanel {
        TextFormattingPanel(theme: .notes, contentSizeCategory: .large)
    }

    func testFormattingStyleKeysMapToTextStyles() {
        for style in YQParagraphStyle.TextStyle.allCases {
            XCTAssertEqual(
                TextFormattingPanel.command(forStyleKey: style.rawValue),
                .setTextStyle(style),
                "样式条的 key 必须与段落样式的 rawValue 一一对应"
            )
        }
        XCTAssertNil(TextFormattingPanel.command(forStyleKey: "不存在的样式"))
    }

    func testTextListsMapToParagraphListKinds() {
        XCTAssertEqual(TextFormattingPanel.listKind(for: .disc), .bulleted)
        XCTAssertEqual(TextFormattingPanel.listKind(for: .hyphen), .dashed)
        XCTAssertEqual(TextFormattingPanel.listKind(for: .decimal), .numbered)
        XCTAssertEqual(TextFormattingPanel.listKind(for: nil), .none, "取消列表要能回到无列表")
    }

    func testEmphasisOnlyTogglesWhenTargetStateDiffers() {
        XCTAssertEqual(TextFormattingPanel.emphasisCommand(.bold, enabled: true, current: false), .toggleEmphasis(.bold))
        XCTAssertNil(TextFormattingPanel.emphasisCommand(.bold, enabled: true, current: true), "已经加粗就不该再翻转")
        XCTAssertEqual(
            TextFormattingPanel.emphasisCommand(.underline, enabled: false, current: true),
            .toggleEmphasis(.underline)
        )
        XCTAssertNil(TextFormattingPanel.emphasisCommand(.italic, enabled: false, current: false))
    }

    func testHighlightMapsAllFiveColorsAndClearsOnNil() {
        XCTAssertEqual(TextFormattingPanel.highlightCommand(current: nil, target: .default), .setHighlight(.purple))
        XCTAssertEqual(TextFormattingPanel.highlightCommand(current: nil, target: .purple), .setHighlight(.purple))
        XCTAssertEqual(TextFormattingPanel.highlightCommand(current: .purple, target: .pink), .setHighlight(.pink))
        XCTAssertEqual(TextFormattingPanel.highlightCommand(current: .pink, target: .orange), .setHighlight(.orange))
        XCTAssertEqual(TextFormattingPanel.highlightCommand(current: .orange, target: .mint), .setHighlight(.mint))
        XCTAssertEqual(TextFormattingPanel.highlightCommand(current: .mint, target: .blue), .setHighlight(.blue))
        XCTAssertEqual(TextFormattingPanel.highlightCommand(current: .blue, target: nil), .setHighlight(nil))
        XCTAssertNil(TextFormattingPanel.highlightCommand(current: .mint, target: .mint), "已是薄荷色时不重复下发命令")
        XCTAssertNil(TextFormattingPanel.highlightCommand(current: nil, target: nil))
    }

    func testChangeValuesTranslateToCommands() {
        let panel = makePanel()
        XCTAssertEqual(panel.command(for: .formattingStyle("heading")), .setTextStyle(.heading))
        XCTAssertEqual(panel.command(for: .textList(.decimal)), .setList(.numbered))
        XCTAssertEqual(panel.command(for: .textList(nil)), .setList(.none))
        XCTAssertEqual(panel.command(for: .textColor(.systemPurple)), .setTextColor(.systemPurple))
        XCTAssertEqual(panel.command(for: .increaseIndentation), .indent(1))
        XCTAssertEqual(panel.command(for: .decreaseIndentation), .indent(-1))
        XCTAssertEqual(panel.command(for: .bold(true)), .toggleEmphasis(.bold))
        XCTAssertNil(panel.command(for: .bold(false)), "光标处本就没加粗，面板回传 false 无需下发命令")
    }

    func testUnsupportedChangeValuesAreIgnored() {
        let panel = makePanel()
        // 字号、对齐、行高由段落样式决定，面板直接改会与段落模型冲突。
        XCTAssertNil(panel.command(for: .fontSize(20)))
        XCTAssertNil(panel.command(for: .increaseFontSize))
        XCTAssertNil(panel.command(for: .lineHeightPointSize(24)))
        XCTAssertNil(panel.command(for: .textAlignment(.center)))
        XCTAssertNil(panel.command(for: .undefined))
    }

    func testPanelForwardsCommandsToHost() {
        let panel = makePanel()
        var received: [YQEditorCommand] = []
        panel.onCommand = { received.append($0) }

        panel.textFormattingViewController(panel.viewController, didChangeValue: .formattingStyle("title"))
        panel.textFormattingViewController(panel.viewController, didChangeValue: .increaseIndentation)

        XCTAssertEqual(received, [.setTextStyle(.title), .indent(1)])
    }
}
