import UIKit

/// 工具条命令：SDK 对外的全部编辑动作。
public enum YQEditorCommand: Equatable, Sendable {
    case setTextStyle(YQParagraphStyle.TextStyle)
    case setList(YQParagraphStyle.ListKind)
    case toggleEmphasis(YQParagraphEditing.Emphasis)
    /// `nil` 表示回到主题默认文字色。
    case setTextColor(UIColor?)
    case indent(Int)
    case insertImage
    case undo
    case redo
}

/// 选区状态快照，供工具条与 `YQEditorController` 联动使用。
public struct YQEditorState: Equatable, Sendable {
    public var textStyle: YQParagraphStyle.TextStyle = .body
    public var listKind: YQParagraphStyle.ListKind = .none
    public var indentLevel: Int = 0
    public var emphases: Set<YQParagraphEditing.Emphasis> = []
    public var canUndo = false
    public var canRedo = false

    public init() {}
}
