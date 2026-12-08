import UIKit

/// 工具条命令：SDK 对外的全部编辑动作。
public enum EditorCommand: Equatable, Sendable {
    case setTextStyle(ParagraphStyle.TextStyle)
    case setList(ParagraphStyle.ListKind)
    case toggleEmphasis(ParagraphEditing.Emphasis)
    /// `nil` 表示回到主题默认文字色。
    case setTextColor(UIColor?)
    case indent(Int)
    case insertImage
    case undo
    case redo
}

/// 选区状态快照，供工具条联动使用。
public struct EditorState: Equatable, Sendable {
    public var textStyle: ParagraphStyle.TextStyle = .body
    public var listKind: ParagraphStyle.ListKind = .none
    public var indentLevel: Int = 0
    public var emphases: Set<ParagraphEditing.Emphasis> = []
    public var canUndo = false
    public var canRedo = false

    public init() {}
}

enum EditorStrings {
    static let format = "格式"
    static let title = "标题"
    static let heading = "小标题"
    static let subheading = "副标题"
    static let body = "正文"
    static let monospaced = "等宽样式"
    static let bulleted = "项目符号列表"
    static let dashed = "短划线列表"
    static let numbered = "编号列表"
    static let checklist = "核对清单"
    static let bold = "粗体"
    static let italic = "斜体"
    static let underline = "下划线"
    static let strikethrough = "删除线"
    static let highlight = "高亮标记"
    static let indent = "缩进"
    static let outdent = "减少缩进"
    static let insertImage = "插入图片"
    static let undo = "撤销"
    static let redo = "重做"
    static let editorLabel = "文本编辑区"
    static let lists = "列表"
    static let noList = "无"

    /// 工具条按钮的无障碍名字（复用面板同一套中文，避免两套文案）。
    static func label(for item: ToolbarItem) -> String {
        switch item {
        case .format: format
        case .checklist: checklist
        case .lists: lists
        case .indentDecrease: outdent
        case .indentIncrease: indent
        case .bold: bold
        case .italic: italic
        case .underline: underline
        case .strikethrough: strikethrough
        case .highlight: highlight
        case .insertImage: insertImage
        case .undo: undo
        case .redo: redo
        }
    }

    static func name(for textStyle: ParagraphStyle.TextStyle) -> String {
        switch textStyle {
        case .title: title
        case .heading: heading
        case .subheading: subheading
        case .body: body
        case .monospaced: monospaced
        }
    }

    static func name(for listKind: ParagraphStyle.ListKind) -> String {
        switch listKind {
        case .none: body
        case .bulleted: bulleted
        case .dashed: dashed
        case .numbered: numbered
        case .checklist: checklist
        }
    }

    static func name(for emphasis: ParagraphEditing.Emphasis) -> String {
        switch emphasis {
        case .bold: bold
        case .italic: italic
        case .underline: underline
        case .strikethrough: strikethrough
        case .highlight: highlight
        }
    }
}
