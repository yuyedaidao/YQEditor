import UIKit

/// 荧光笔配色：与 iOS 18+ TextKit 2 原生五色高亮及系统备忘录一一对应。
public enum YQHighlightColor: String, CaseIterable, Hashable, Sendable {
    case purple
    case pink
    case orange
    case mint
    case blue
}

extension YQHighlightColor {
    /// 映射到 TextKit 2 原生 `NSTextHighlightColorScheme`。
    var textHighlightColorScheme: NSAttributedString.TextHighlightColorScheme {
        switch self {
        case .purple: .purple
        case .pink: .pink
        case .orange: .orange
        case .mint: .mint
        case .blue: .blue
        }
    }

    /// 映射到系统格式面板 `UITextFormattingViewController.Highlight`。
    var formattingHighlight: UITextFormattingViewController.Highlight {
        switch self {
        case .purple: .purple
        case .pink: .pink
        case .orange: .orange
        case .mint: .mint
        case .blue: .blue
        }
    }

    /// 供工具条色点与按钮着色使用的系统标准色。
    var swatchColor: UIColor {
        switch self {
        case .purple: .systemPurple
        case .pink: .systemPink
        case .orange: .systemOrange
        case .mint: .systemMint
        case .blue: .systemBlue
        }
    }

    init?(textHighlightColorScheme scheme: NSAttributedString.TextHighlightColorScheme, defaultColor: YQHighlightColor = .purple) {
        switch scheme {
        case .purple: self = .purple
        case .pink: self = .pink
        case .orange: self = .orange
        case .mint: self = .mint
        case .blue: self = .blue
        case .default: self = defaultColor
        default: return nil
        }
    }

    init?(formattingHighlight highlight: UITextFormattingViewController.Highlight, defaultColor: YQHighlightColor = .purple) {
        switch highlight {
        case .purple: self = .purple
        case .pink: self = .pink
        case .orange: self = .orange
        case .mint: self = .mint
        case .blue: self = .blue
        case .default: self = defaultColor
        default: return nil
        }
    }
}

/// 工具条命令：SDK 对外的全部编辑动作。
public enum YQEditorCommand: Equatable, Sendable {
    case setTextStyle(YQParagraphStyle.TextStyle)
    case setList(YQParagraphStyle.ListKind)
    case toggleEmphasis(YQParagraphEditing.Emphasis)
    /// `nil` 表示清除荧光笔高亮，非空表示应用对应配色的原生荧光笔效果。
    case setHighlight(YQHighlightColor?)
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
    /// 当前光标或选区的荧光笔配色；`nil` 表示未启用荧光笔或选区内包含混合高亮色。
    public var highlightColor: YQHighlightColor?
    public var canUndo = false
    public var canRedo = false

    public init() {}
}
