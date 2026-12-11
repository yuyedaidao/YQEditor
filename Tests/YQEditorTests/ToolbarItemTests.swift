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
        let view = YQEditorTextView()
        XCTAssertNotNil(view.inputAccessoryView)

        view.toolbarItems = []
        XCTAssertNil(view.inputAccessoryView, "toolbarItems 为空时应自动隐藏键盘工具条")

        view.toolbarItems = [.bold, .italic]
        XCTAssertNotNil(view.inputAccessoryView, "恢复非空 toolbarItems 后应重新挂载工具条")
    }
}
