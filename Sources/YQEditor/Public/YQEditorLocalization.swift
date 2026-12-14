import Foundation

/// 编辑器 UI 与无障碍文案配置。
///
/// 默认值 `.system` 会根据系统语言自动从 `Bundle.module` 加载简体中文（`zh-Hans`）或英文（`en`）；
/// 宿主也可通过构造器覆盖任意字段，用于自定义文案或接入其他语种。
public struct YQEditorLocalization: Sendable, Equatable {
    public var format: String
    public var title: String
    public var heading: String
    public var subheading: String
    public var body: String
    public var monospaced: String
    public var bulleted: String
    public var dashed: String
    public var numbered: String
    public var checklist: String
    public var lists: String
    public var noList: String
    public var bold: String
    public var italic: String
    public var underline: String
    public var strikethrough: String
    public var highlight: String
    public var highlightPurple: String
    public var highlightPink: String
    public var highlightOrange: String
    public var highlightMint: String
    public var highlightBlue: String
    public var indent: String
    public var outdent: String
    public var insertImage: String
    public var undo: String
    public var redo: String
    public var editorLabel: String

    public init(
        format: String? = nil,
        title: String? = nil,
        heading: String? = nil,
        subheading: String? = nil,
        body: String? = nil,
        monospaced: String? = nil,
        bulleted: String? = nil,
        dashed: String? = nil,
        numbered: String? = nil,
        checklist: String? = nil,
        lists: String? = nil,
        noList: String? = nil,
        bold: String? = nil,
        italic: String? = nil,
        underline: String? = nil,
        strikethrough: String? = nil,
        highlight: String? = nil,
        highlightPurple: String? = nil,
        highlightPink: String? = nil,
        highlightOrange: String? = nil,
        highlightMint: String? = nil,
        highlightBlue: String? = nil,
        indent: String? = nil,
        outdent: String? = nil,
        insertImage: String? = nil,
        undo: String? = nil,
        redo: String? = nil,
        editorLabel: String? = nil
    ) {
        self.format = format ?? Self.localized("editor.format", fallback: "格式")
        self.title = title ?? Self.localized("editor.style.title", fallback: "标题")
        self.heading = heading ?? Self.localized("editor.style.heading", fallback: "小标题")
        self.subheading = subheading ?? Self.localized("editor.style.subheading", fallback: "副标题")
        self.body = body ?? Self.localized("editor.style.body", fallback: "正文")
        self.monospaced = monospaced ?? Self.localized("editor.style.monospaced", fallback: "等宽样式")
        self.bulleted = bulleted ?? Self.localized("editor.list.bulleted", fallback: "项目符号")
        self.dashed = dashed ?? Self.localized("editor.list.dashed", fallback: "短划线")
        self.numbered = numbered ?? Self.localized("editor.list.numbered", fallback: "编号")
        self.checklist = checklist ?? Self.localized("editor.list.checklist", fallback: "核对清单")
        self.lists = lists ?? Self.localized("editor.list.lists", fallback: "列表")
        self.noList = noList ?? Self.localized("editor.list.none", fallback: "无")
        self.bold = bold ?? Self.localized("editor.emphasis.bold", fallback: "粗体")
        self.italic = italic ?? Self.localized("editor.emphasis.italic", fallback: "斜体")
        self.underline = underline ?? Self.localized("editor.emphasis.underline", fallback: "下划线")
        self.strikethrough = strikethrough ?? Self.localized("editor.emphasis.strikethrough", fallback: "删除线")
        self.highlight = highlight ?? Self.localized("editor.emphasis.highlight", fallback: "高亮标记")
        self.highlightPurple = highlightPurple ?? Self.localized("editor.highlight.purple", fallback: "紫色")
        self.highlightPink = highlightPink ?? Self.localized("editor.highlight.pink", fallback: "粉色")
        self.highlightOrange = highlightOrange ?? Self.localized("editor.highlight.orange", fallback: "橙色")
        self.highlightMint = highlightMint ?? Self.localized("editor.highlight.mint", fallback: "薄荷色")
        self.highlightBlue = highlightBlue ?? Self.localized("editor.highlight.blue", fallback: "蓝色")
        self.indent = indent ?? Self.localized("editor.action.indent", fallback: "缩进")
        self.outdent = outdent ?? Self.localized("editor.action.outdent", fallback: "减少缩进")
        self.insertImage = insertImage ?? Self.localized("editor.action.insertImage", fallback: "插入图片")
        self.undo = undo ?? Self.localized("editor.action.undo", fallback: "撤销")
        self.redo = redo ?? Self.localized("editor.action.redo", fallback: "重做")
        self.editorLabel = editorLabel ?? Self.localized("editor.accessibility.editorLabel", fallback: "文本编辑区")
    }

    /// 跟随当前系统语言自动加载内置资源。
    public static var system: YQEditorLocalization {
        YQEditorLocalization()
    }

    /// 按指定语言代码从 `Bundle.module` 加载内置文案（如 `"en"`、`"zh-Hans"`），找不到时回落 `.system`。
    public static func bundled(languageCode: String) -> YQEditorLocalization {
        guard let path = Bundle.module.path(forResource: languageCode, ofType: "lproj"),
              let bundle = Bundle(path: path) else {
            return .system
        }
        return YQEditorLocalization(
            format: localized("editor.format", fallback: "格式", bundle: bundle),
            title: localized("editor.style.title", fallback: "标题", bundle: bundle),
            heading: localized("editor.style.heading", fallback: "小标题", bundle: bundle),
            subheading: localized("editor.style.subheading", fallback: "副标题", bundle: bundle),
            body: localized("editor.style.body", fallback: "正文", bundle: bundle),
            monospaced: localized("editor.style.monospaced", fallback: "等宽样式", bundle: bundle),
            bulleted: localized("editor.list.bulleted", fallback: "项目符号", bundle: bundle),
            dashed: localized("editor.list.dashed", fallback: "短划线", bundle: bundle),
            numbered: localized("editor.list.numbered", fallback: "编号", bundle: bundle),
            checklist: localized("editor.list.checklist", fallback: "核对清单", bundle: bundle),
            lists: localized("editor.list.lists", fallback: "列表", bundle: bundle),
            noList: localized("editor.list.none", fallback: "无", bundle: bundle),
            bold: localized("editor.emphasis.bold", fallback: "粗体", bundle: bundle),
            italic: localized("editor.emphasis.italic", fallback: "斜体", bundle: bundle),
            underline: localized("editor.emphasis.underline", fallback: "下划线", bundle: bundle),
            strikethrough: localized("editor.emphasis.strikethrough", fallback: "删除线", bundle: bundle),
            highlight: localized("editor.emphasis.highlight", fallback: "高亮标记", bundle: bundle),
            highlightPurple: localized("editor.highlight.purple", fallback: "紫色", bundle: bundle),
            highlightPink: localized("editor.highlight.pink", fallback: "粉色", bundle: bundle),
            highlightOrange: localized("editor.highlight.orange", fallback: "橙色", bundle: bundle),
            highlightMint: localized("editor.highlight.mint", fallback: "薄荷色", bundle: bundle),
            highlightBlue: localized("editor.highlight.blue", fallback: "蓝色", bundle: bundle),
            indent: localized("editor.action.indent", fallback: "缩进", bundle: bundle),
            outdent: localized("editor.action.outdent", fallback: "减少缩进", bundle: bundle),
            insertImage: localized("editor.action.insertImage", fallback: "插入图片", bundle: bundle),
            undo: localized("editor.action.undo", fallback: "撤销", bundle: bundle),
            redo: localized("editor.action.redo", fallback: "重做", bundle: bundle),
            editorLabel: localized("editor.accessibility.editorLabel", fallback: "文本编辑区", bundle: bundle)
        )
    }

    public func label(for item: YQEditorToolbarItem) -> String {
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

    public func name(for textStyle: YQParagraphStyle.TextStyle) -> String {
        switch textStyle {
        case .title: title
        case .heading: heading
        case .subheading: subheading
        case .body: body
        case .monospaced: monospaced
        }
    }

    public func name(for listKind: YQParagraphStyle.ListKind) -> String {
        switch listKind {
        case .none: body
        case .bulleted: bulleted
        case .dashed: dashed
        case .numbered: numbered
        case .checklist: checklist
        }
    }

    public func name(for emphasis: YQParagraphEditing.Emphasis) -> String {
        switch emphasis {
        case .bold: bold
        case .italic: italic
        case .underline: underline
        case .strikethrough: strikethrough
        case .highlight: highlight
        }
    }

    public func name(for highlightColor: YQHighlightColor) -> String {
        switch highlightColor {
        case .purple: highlightPurple
        case .pink: highlightPink
        case .orange: highlightOrange
        case .mint: highlightMint
        case .blue: highlightBlue
        }
    }

    private static func localized(
        _ key: String,
        fallback: String,
        bundle: Bundle = .module
    ) -> String {
        NSLocalizedString(key, tableName: "Localizable", bundle: bundle, value: fallback, comment: "")
    }
}
