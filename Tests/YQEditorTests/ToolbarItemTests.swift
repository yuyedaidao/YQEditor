import XCTest
@testable import YQEditor

@MainActor
final class ToolbarItemTests: XCTestCase {
    /// 宿主可以自定义工具条条目，默认全摆；每个条目在中英文内置本地化中都必须有可读的无障碍名字。
    func testEveryToolbarItemHasLocalizedLabel() {
        XCTAssertEqual(YQEditorToolbarItem.allCases.count, 13)
        let chinese = YQEditorLocalization.bundled(languageCode: "zh-Hans")
        let english = YQEditorLocalization.bundled(languageCode: "en")
        for item in YQEditorToolbarItem.allCases {
            XCTAssertFalse(YQEditorLocalization.system.label(for: item).isEmpty, "\(item) 缺默认按钮名字")
            XCTAssertFalse(chinese.label(for: item).isEmpty, "\(item) 缺中文按钮名字")
            XCTAssertFalse(english.label(for: item).isEmpty, "\(item) 缺英文按钮名字")
        }
        XCTAssertEqual(chinese.format, "格式")
        XCTAssertEqual(english.format, "Format")
        XCTAssertEqual(english.checklist, "Checklist")
    }

    func testToolbarDeduplicatesRepeatedItemsPreservingOrder() {
        let toolbar = FormatToolbar(items: [.bold, .italic, .bold, .undo, .italic])
        XCTAssertEqual(toolbar.displayedItems, [.bold, .italic, .undo], "重复工具条条目必须保序去重")
    }

    func testEmptyToolbarItemsHidesInputAccessoryViewAndRestoresWhenNonEmpty() {
        let view = YQTextView()
        XCTAssertNotNil(view.textView.inputAccessoryView)

        view.toolbarItems = []
        XCTAssertNil(view.textView.inputAccessoryView, "toolbarItems 为空时应自动隐藏键盘工具条")

        view.toolbarItems = [.bold, .italic]
        XCTAssertNotNil(view.textView.inputAccessoryView, "恢复非空 toolbarItems 后应重新挂载工具条")
    }

    func testFormatButtonUsesSemibold17ptFont() throws {
        let toolbar = FormatToolbar(items: [.format])
        let root = try XCTUnwrap(toolbar.items?.first?.customView)
        let formatButton = try XCTUnwrap(findButton(titled: toolbar.localization.format, in: root))
        let font = try XCTUnwrap(formatButton.titleLabel?.font)
        XCTAssertEqual(font.pointSize, 17, accuracy: 0.1)
        let traits = font.fontDescriptor.object(forKey: .traits) as? [UIFontDescriptor.TraitKey: Any]
        let weight = (traits?[.weight] as? CGFloat) ?? 0
        XCTAssertGreaterThanOrEqual(weight, UIFont.Weight.semibold.rawValue - 0.01, "「格式」按钮应使用半粗体字重")
    }

    private func findButton(titled title: String, in root: UIView) -> UIButton? {
        if let button = root as? UIButton, button.title(for: .normal) == title {
            return button
        }
        for subview in root.subviews {
            if let found = findButton(titled: title, in: subview) {
                return found
            }
        }
        return nil
    }
}
