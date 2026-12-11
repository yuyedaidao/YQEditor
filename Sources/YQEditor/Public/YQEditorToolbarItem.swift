import UIKit

/// 工具条可摆的按钮。宿主可以只挑一部分，默认全摆。
public enum YQEditorToolbarItem: String, CaseIterable, Sendable {
    case format
    case checklist
    case lists
    case indentDecrease
    case indentIncrease
    case bold
    case italic
    case underline
    case strikethrough
    case highlight
    case insertImage
    case undo
    case redo
}
