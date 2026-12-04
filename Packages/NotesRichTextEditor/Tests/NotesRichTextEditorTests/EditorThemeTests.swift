import XCTest
@testable import NotesRichTextEditor

final class EditorThemeTests: XCTestCase {
    /// 系统格式面板会对 `FormattingStyle` 的预览字体再跑一次 `UIFontMetrics`；
    /// 传 `scaledFont(for:)` 的产物会在那一步抛 NSException 把 App abort 掉（点「格式」直接崩）。
    func testUnscaledFontsSurviveASecondScaling() {
        for style in ParagraphStyle.TextStyle.allCases {
            _ = UIFontMetrics(forTextStyle: .body).scaledFont(for: EditorTheme.notes.unscaledFont(for: style))
        }
    }

    func testUnscaledFontsGrowWithDynamicType() {
        let large = EditorTheme.notes.font(for: .body, contentSizeCategory: .large)
        let accessibility = EditorTheme.notes.font(for: .body, contentSizeCategory: .accessibilityExtraExtraExtraLarge)

        XCTAssertEqual(large.pointSize, EditorTheme.notes.unscaledFont(for: .body).pointSize, accuracy: 0.5)
        XCTAssertGreaterThan(accessibility.pointSize, large.pointSize)
    }
}
