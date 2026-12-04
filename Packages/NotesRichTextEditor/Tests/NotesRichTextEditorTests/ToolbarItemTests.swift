import XCTest
@testable import NotesRichTextEditor

final class ToolbarItemTests: XCTestCase {
    /// 宿主可以自定义工具条条目，默认全摆；每个条目都必须有可读的无障碍名字。
    func testEveryToolbarItemHasLabel() {
        XCTAssertEqual(ToolbarItem.allCases.count, 13)
        for item in ToolbarItem.allCases {
            XCTAssertFalse(EditorStrings.label(for: item).isEmpty, "\(item) 缺按钮名字")
        }
    }
}
