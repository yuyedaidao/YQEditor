import UIKit

/// 编辑内核：持有文档、执行全部格式命令并记录局部撤销信息。不依赖 UI，可直接单测。
///
/// 支持直接绑定外部 `NSTextStorage` 作为唯一数据源（Single Source of Truth），
/// 所有写操作自动包裹在 `beginEditing()` / `endEditing()` 事务内，避免全量拷贝与整篇重排。
@MainActor
public final class YQEditorSession: NSObject {
    /// 底层可变存储（仅模块内部访问）：视图场景直接指向 `UITextView.textStorage`，
    /// 外部调用方通过 `attributedText` / `string` / `length` / `attribute(_:at:effectiveRange:)` 只读访问，
    /// 编译期杜绝绕过内核直接篡改底层存储。
    let storage: NSMutableAttributedString
    var text: NSMutableAttributedString {
        storage
    }

    /// 当前文档的不可变快照，可安全跨边界传递或持久化。
    public var attributedText: NSAttributedString {
        NSAttributedString(attributedString: storage)
    }

    /// 当前文档的 UTF-16 长度。
    public var length: Int {
        storage.length
    }

    /// 当前文档的纯文本内容。
    public var string: String {
        storage.string
    }

    public var theme: YQEditorTheme
    public var contentSizeCategory: UIContentSizeCategory

    /// 文末 0 字符空段（含 0 字符空文档与以 `\n` 结尾的末尾空行）待落盘的段落样式。
    /// 独立托管于会话层，绝不回退借写前一个 `\n`，从而彻底避免连续空行（`\n\n`）下污染上一行空白行。
    private var trailingEmptyParagraphStyle: YQParagraphStyle = .body

    /// 一次命令的局部改动：只持有受影响段落的「改动前」内容，撤销与文档总大小无关。
    struct TextEdit {
        let before: NSRange
        let beforeText: NSAttributedString
        let after: NSRange
    }

    /// 最近一次命令的改动范围，供调用方组装撤销记录。
    private(set) var lastEdit: TextEdit?

    public convenience init(
        text: NSAttributedString = NSAttributedString(),
        theme: YQEditorTheme = .notes,
        contentSizeCategory: UIContentSizeCategory = .large
    ) {
        self.init(
            storage: NSMutableAttributedString(attributedString: text),
            theme: theme,
            contentSizeCategory: contentSizeCategory
        )
    }

    /// 直接以调用方的可变存储（如 `UITextView.textStorage`）作为唯一数据源。
    init(
        storage: NSMutableAttributedString,
        theme: YQEditorTheme = .notes,
        contentSizeCategory: UIContentSizeCategory = .large
    ) {
        self.storage = storage
        self.theme = theme
        self.contentSizeCategory = contentSizeCategory
        super.init()
    }

    // MARK: - 事务批处理

    /// 若底层存储是 `NSTextStorage`，自动包裹在成对的 `beginEditing` / `endEditing` 中，
    /// 让 TextKit 2 仅处理局部改动并保证异常/早退路径下计数平衡。
    @discardableResult
    func performStorageEdit<T>(_ body: () -> T) -> T {
        if let textStorage = text as? NSTextStorage {
            textStorage.beginEditing()
            defer { textStorage.endEditing() }
            return body()
        }
        return body()
    }

    // MARK: - 读取

    /// 安全读取指定位置的单个属性；文档为空或位置越界时返回 `nil`。
    public func attribute(
        _ key: NSAttributedString.Key,
        at location: Int,
        effectiveRange: NSRangePointer? = nil
    ) -> Any? {
        guard location >= 0, location < storage.length else { return nil }
        return storage.attribute(key, at: location, effectiveRange: effectiveRange)
    }

    private func isTrailingEmptyParagraph(_ paragraph: NSRange) -> Bool {
        paragraph.length == 0 && paragraph.location == text.length
    }

    public func style(at index: Int) -> YQParagraphStyle {
        guard text.length > 0 else { return trailingEmptyParagraphStyle }
        let paragraph = YQParagraphEditing.paragraphRange(in: text, at: index)
        if isTrailingEmptyParagraph(paragraph) {
            return trailingEmptyParagraphStyle
        }
        return YQParagraphEditing.style(in: text, at: index)
    }

    /// 重置文末 0 字符空段的预置段落样式（例如删光全文或文末空段已输入真实字符落盘后）。
    func resetTrailingEmptyParagraphStyle() {
        trailingEmptyParagraphStyle = .body
    }

    public func hasEmphasis(_ emphasis: YQParagraphEditing.Emphasis, in range: NSRange) -> Bool {
        YQParagraphEditing.hasEmphasis(emphasis, in: text, range: safeRange(range))
    }

    /// 读取选区统一生效的荧光笔配色；未高亮或混合配色时返回 `nil`。
    public func highlightColor(in range: NSRange) -> YQHighlightColor? {
        YQParagraphEditing.highlightColor(
            in: text,
            range: safeRange(range),
            defaultColor: theme.defaultHighlightColor
        )
    }

    // MARK: - 文档载入

    public func setDocument(_ attributedString: NSAttributedString) {
        trailingEmptyParagraphStyle = .body
        performStorageEdit {
            text.setAttributedString(attributedString)
            normalizeInternal()
        }
    }

    /// 用外部内容原地替换文档，不做规范化（避免打断输入与 IME）。
    public func setDocumentWithoutNormalizing(_ attributedString: NSAttributedString) {
        trailingEmptyParagraphStyle = .body
        performStorageEdit {
            text.setAttributedString(attributedString)
        }
    }

    /// 补齐段落属性、重建清单圆点；从右向左处理以保持段落范围有效。
    public func normalize() {
        performStorageEdit {
            normalizeInternal()
        }
    }

    private func normalizeInternal() {
        guard text.length > 0 else { return }
        let styleByParagraph = YQParagraphEditing.paragraphRanges(in: text).map { paragraph in
            // 不能把 `paragraph.location` 夹紧成 `text.length - 1`，否则文末空段会误读成上一段样式。
            (paragraph, YQParagraphEditing.style(in: text, at: paragraph.location))
        }
        for (paragraph, style) in styleByParagraph.reversed() {
            let target = YQParagraphEditing.writableRange(for: paragraph, in: text)
            guard target.length > 0 else { continue }
            text.addAttribute(YQTextAttribute.paragraphStyle, value: style.encoded, range: target)
            text.addAttribute(.paragraphStyle, value: YQParagraphEditing.makeParagraphStyle(for: style, theme: theme), range: target)
            if style.listKind != .none {
                ensureListMarker(in: paragraph, style: style)
            }
        }
        renumberNumberedLists()
        applyChecklistDecoration()
    }

    // MARK: - 段落命令

    public func setTextStyle(_ textStyle: YQParagraphStyle.TextStyle, in range: NSRange) {
        let initialParagraphs = YQParagraphEditing.paragraphRanges(in: text, intersecting: range)
        if text.length == 0 || (initialParagraphs.count == 1 && isTrailingEmptyParagraph(initialParagraphs[0])) {
            trailingEmptyParagraphStyle.textStyle = textStyle
            lastEdit = nil
            return
        }
        performChange(in: range) { session in
            for paragraph in YQParagraphEditing.paragraphRanges(in: session.text, intersecting: range) {
                if session.isTrailingEmptyParagraph(paragraph) {
                    session.trailingEmptyParagraphStyle.textStyle = textStyle
                    continue
                }
                var style = session.style(at: paragraph.location)
                style.textStyle = textStyle
                session.apply(style, to: paragraph)
                YQParagraphEditing.applyFont(
                    textStyle,
                    to: session.text,
                    range: session.safeRange(paragraph),
                    theme: session.theme,
                    contentSizeCategory: session.contentSizeCategory
                )
            }
        }
    }

    /// 点击同一列表类型即取消列表；所有 4 类列表均使用显式前缀标记（`•\t`、`–\t`、`1.\t`、`[○]\t`），
    /// 空文档与文末空段点击列表会先插入前缀再写入段落样式，绝不回退污染前一个 `\n`。
    public func setList(_ listKind: YQParagraphStyle.ListKind, in range: NSRange) {
        let initialParagraphs = YQParagraphEditing.paragraphRanges(in: text, intersecting: range)
        let isOnlyTrailingEmpty = text.length == 0
            || (initialParagraphs.count == 1 && isTrailingEmptyParagraph(initialParagraphs[0]))
        if isOnlyTrailingEmpty, listKind == .none || trailingEmptyParagraphStyle.listKind == listKind {
            trailingEmptyParagraphStyle.listKind = .none
            trailingEmptyParagraphStyle.checklistState = nil
            lastEdit = nil
            return
        }

        performChange(in: range, expandingNumberedList: true) { session in
            let paragraphs = YQParagraphEditing.paragraphRanges(in: session.text, intersecting: range)
            let isRemoving = paragraphs.first.map { session.style(at: $0.location).listKind == listKind } ?? false
            let effective: YQParagraphStyle.ListKind = isRemoving ? .none : listKind

            for paragraph in paragraphs.reversed() {
                let wasTrailingEmpty = session.isTrailingEmptyParagraph(paragraph)
                var style = session.style(at: paragraph.location)
                style.listKind = effective
                style.checklistState = effective == .checklist ? (style.checklistState ?? .unchecked) : nil

                if effective == .none {
                    session.removeListMarker(in: session.safeRange(paragraph))
                    if session.text.length == 0 || paragraph.location >= session.text.length {
                        session.trailingEmptyParagraphStyle = style
                    } else {
                        let updatedParagraph = YQParagraphEditing.paragraphRange(
                            in: session.text,
                            at: min(paragraph.location, session.text.length)
                        )
                        if session.isTrailingEmptyParagraph(updatedParagraph) {
                            session.trailingEmptyParagraphStyle = style
                        } else {
                            session.apply(style, to: updatedParagraph)
                        }
                    }
                } else {
                    if wasTrailingEmpty {
                        session.trailingEmptyParagraphStyle = .body
                    }
                    // 先插入可见列表前缀使空段拥有真实字符，再应用段落样式，杜绝污染前一段空白行。
                    session.syncListMarker(style: style, in: paragraph)
                    let refreshedParagraph = YQParagraphEditing.paragraphRange(
                        in: session.text,
                        at: min(paragraph.location, max(session.text.length - 1, 0))
                    )
                    session.apply(style, to: refreshedParagraph)
                }
            }
            if session.text.length == 0 {
                session.trailingEmptyParagraphStyle.listKind = .none
                session.trailingEmptyParagraphStyle.checklistState = nil
            } else {
                session.renumberNumberedLists()
            }
        }
    }

    public func toggleEmphasis(_ emphasis: YQParagraphEditing.Emphasis, in range: NSRange) {
        performChange(in: range) { session in
            YQParagraphEditing.toggle(emphasis, in: session.text, range: session.safeRange(range), theme: session.theme)
        }
    }

    /// 设置或清除选区的原生五色荧光笔高亮；与自定义文字颜色正交共存。
    public func setHighlight(_ color: YQHighlightColor?, in range: NSRange) {
        performChange(in: range) { session in
            YQParagraphEditing.setHighlight(color, in: session.text, range: session.safeRange(range))
        }
    }

    /// 文字颜色直接写 `.foregroundColor`：RTFD 往返天然保留，跳过附件与列表前缀。
    public func setTextColor(_ color: UIColor?, in range: NSRange) {
        performChange(in: range) { session in
            let target = session.safeRange(range)
            guard target.length > 0 else { return }
            let resolved = color ?? session.theme.textColor
            session.text.enumerateAttributes(in: target, options: []) { attrs, runRange, _ in
                guard attrs[.attachment] == nil, attrs[YQTextAttribute.listMarker] == nil else { return }
                session.text.addAttribute(.foregroundColor, value: resolved, range: runRange)
            }
        }
    }

    public func indent(delta: Int, in range: NSRange) {
        let initialParagraphs = YQParagraphEditing.paragraphRanges(in: text, intersecting: range)
        if text.length == 0 || (initialParagraphs.count == 1 && isTrailingEmptyParagraph(initialParagraphs[0])) {
            let target = min(max(trailingEmptyParagraphStyle.indentLevel + delta, 0), YQParagraphStyle.maxIndentLevel)
            trailingEmptyParagraphStyle.indentLevel = target
            lastEdit = nil
            return
        }
        performChange(in: range, expandingNumberedList: true) { session in
            for paragraph in YQParagraphEditing.paragraphRanges(in: session.text, intersecting: range) {
                if session.isTrailingEmptyParagraph(paragraph) {
                    let target = min(max(session.trailingEmptyParagraphStyle.indentLevel + delta, 0), YQParagraphStyle.maxIndentLevel)
                    session.trailingEmptyParagraphStyle.indentLevel = target
                    continue
                }
                var style = session.style(at: paragraph.location)
                let target = min(max(style.indentLevel + delta, 0), YQParagraphStyle.maxIndentLevel)
                guard target != style.indentLevel else { continue }
                style.indentLevel = target
                session.apply(style, to: paragraph)
            }
            session.renumberNumberedLists()
        }
    }

    public func toggleChecklist(in range: NSRange) {
        performChange(in: range) { session in
            for paragraph in YQParagraphEditing.paragraphRanges(in: session.text, intersecting: range) {
                var style = session.style(at: paragraph.location)
                guard style.listKind == .checklist else { continue }
                style.checklistState = (style.checklistState ?? .unchecked) == .checked ? .unchecked : .checked
                session.apply(style, to: paragraph)
                session.syncListMarker(style: style, in: paragraph)
            }
        }
    }

    // MARK: - 换行与列表延续

    /// 处理 Return：
    /// - 空列表项（无选区）：不额外插入换行；有缩进时先减少一级缩进并重算编号，0 级缩进时原地移除前缀退出列表。
    /// - 非空列表项：延续当前列表并立即在新行插入显式前缀（`•\t` / `–\t` / 递增编号 / `[○]\t`），光标落于符号后方。
    /// - 非列表的标题/小标题/副标题在行尾按回车：新段落自动回落为 `.body` 正文样式。
    public func insertNewline(at range: NSRange) -> Int {
        performStorageEdit {
            let safe = safeRange(range)
            if text.length == 0 {
                if trailingEmptyParagraphStyle.listKind != .none {
                    if trailingEmptyParagraphStyle.indentLevel > 0 {
                        trailingEmptyParagraphStyle.indentLevel -= 1
                    } else {
                        trailingEmptyParagraphStyle.listKind = .none
                        trailingEmptyParagraphStyle.checklistState = nil
                    }
                    lastEdit = nil
                    return 0
                }
            }

            let paragraph = YQParagraphEditing.paragraphRange(in: text, at: safe.location)
            let current = style(at: paragraph.location)
            let content = paragraphContent(in: paragraph)
            let lengthBefore = text.length
            let scope = affectedScope(for: safe, expandingNumberedList: current.listKind == .numbered)
            let beforeText = text.attributedSubstring(from: scope)

            // 1. 空列表项按回车（无选区）：优先退缩进，0 级时原地清除前缀退出列表，不额外换行。
            if current.listKind != .none,
               safe.length == 0,
               content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                var updated = current
                if updated.indentLevel > 0 {
                    updated.indentLevel -= 1
                    apply(updated, to: paragraph)
                    renumberNumberedLists()
                    let refreshedParagraph = YQParagraphEditing.paragraphRange(
                        in: text,
                        at: min(paragraph.location, text.length)
                    )
                    let markerLength = YQParagraphEditing.listMarkerLength(in: text, paragraph: refreshedParagraph)
                    recordEdit(scope: scope, beforeText: beforeText, lengthBefore: lengthBefore)
                    return min(refreshedParagraph.location + markerLength, text.length)
                } else {
                    updated.listKind = .none
                    updated.checklistState = nil
                    removeListMarker(in: safeRange(paragraph))
                    if text.length == 0 || paragraph.location >= text.length {
                        trailingEmptyParagraphStyle = updated
                        if text.length > 0 {
                            renumberNumberedLists()
                            let updatedScope = NSRange(
                                location: scope.location,
                                length: max(scope.length + text.length - lengthBefore, 0)
                            )
                            applyChecklistDecoration(in: updatedScope)
                        }
                    } else {
                        let updatedParagraph = YQParagraphEditing.paragraphRange(
                            in: text,
                            at: min(paragraph.location, text.length)
                        )
                        if isTrailingEmptyParagraph(updatedParagraph) {
                            trailingEmptyParagraphStyle = updated
                        } else {
                            apply(updated, to: updatedParagraph)
                        }
                        renumberNumberedLists()
                        let updatedScope = NSRange(
                            location: scope.location,
                            length: max(scope.length + text.length - lengthBefore, 0)
                        )
                        applyChecklistDecoration(in: updatedScope)
                    }
                    recordEdit(scope: scope, beforeText: beforeText, lengthBefore: lengthBefore)
                    return min(paragraph.location, text.length)
                }
            }

            // 判断光标是否位于当前段落正文行尾（用于标题类行尾回车回落正文）。
            let isAtParagraphEnd: Bool = {
                guard safe.length == 0 else { return false }
                let paragraphEnd = paragraph.location + paragraph.length
                if paragraph.length > 0,
                   paragraphEnd <= text.length,
                   (text.string as NSString).character(at: paragraphEnd - 1) == 0x0A
                {
                    return safe.location == paragraphEnd - 1
                }
                return safe.location == paragraphEnd
            }()

            // 显式为新插入的换行符写入当前段落样式，防止连续空行误继承前一段的列表或标题属性。
            text.replaceCharacters(
                in: safe,
                with: NSAttributedString(string: "\n", attributes: newlineAttributes(for: current))
            )
            let caret = safe.location + 1
            let newParagraph = YQParagraphEditing.paragraphRange(in: text, at: caret)

            var result = min(caret, text.length)
            if current.listKind != .none {
                var continuation = current
                continuation.checklistState = current.listKind == .checklist ? .unchecked : nil
                trailingEmptyParagraphStyle = .body
                let inserted = ensureListMarker(in: newParagraph, style: continuation)
                let refreshedForApply = YQParagraphEditing.paragraphRange(
                    in: text,
                    at: min(caret, max(text.length - 1, 0))
                )
                apply(continuation, to: refreshedForApply)
                renumberNumberedLists()
                let refreshedNewParagraph = YQParagraphEditing.paragraphRange(in: text, at: min(caret, text.length))
                let actualMarkerLength = YQParagraphEditing.listMarkerLength(in: text, paragraph: refreshedNewParagraph)
                result = min(caret + max(actualMarkerLength, inserted), text.length)
                let updatedScope = NSRange(
                    location: scope.location,
                    length: max(scope.length + text.length - lengthBefore, 0)
                )
                applyChecklistDecoration(in: updatedScope)
            } else if isAtParagraphEnd,
                      current.textStyle == .title || current.textStyle == .heading || current.textStyle == .subheading
            {
                // 标题/小标题/副标题在行尾按回车：新段落自动回落正文样式。
                var bodyStyle = current
                bodyStyle.textStyle = .body
                if isTrailingEmptyParagraph(newParagraph) {
                    trailingEmptyParagraphStyle = bodyStyle
                } else {
                    apply(bodyStyle, to: newParagraph)
                    let target = YQParagraphEditing.writableRange(for: safeRange(newParagraph), in: text)
                    if target.length > 0 {
                        YQParagraphEditing.applyFont(
                            .body,
                            to: text,
                            range: target,
                            theme: theme,
                            contentSizeCategory: contentSizeCategory
                        )
                    }
                }
            } else if isTrailingEmptyParagraph(newParagraph) {
                trailingEmptyParagraphStyle = current
            }
            recordEdit(scope: scope, beforeText: beforeText, lengthBefore: lengthBefore)
            return result
        }
    }

    /// 列表行首前缀处按退格时调用（涵盖项目符号、短划线、编号与核对清单）：
    /// 有缩进时先减少一级缩进并保持在符号后方；0 级缩进时原地移除前缀退出列表，保留正文文字。
    @discardableResult
    public func handleListPrefixBackspace(in range: NSRange) -> Int {
        performStorageEdit {
            let safe = safeRange(range)
            let paragraph = YQParagraphEditing.paragraphRange(in: text, at: safe.location)
            var current = style(at: paragraph.location)
            guard current.listKind != .none else { return safe.location }

            let wasNumbered = current.listKind == .numbered
            let scope = affectedScope(for: paragraph, expandingNumberedList: wasNumbered)
            let beforeText = text.attributedSubstring(from: scope)
            let lengthBefore = text.length

            if current.indentLevel > 0 {
                current.indentLevel -= 1
                apply(current, to: paragraph)
                renumberNumberedLists()
                let refreshed = YQParagraphEditing.paragraphRange(in: text, at: min(paragraph.location, text.length))
                let markerLength = YQParagraphEditing.listMarkerLength(in: text, paragraph: refreshed)
                recordEdit(scope: scope, beforeText: beforeText, lengthBefore: lengthBefore)
                return min(refreshed.location + markerLength, text.length)
            }

            removeListMarker(in: safeRange(paragraph))
            current.listKind = .none
            current.checklistState = nil
            if text.length == 0 || paragraph.location >= text.length {
                trailingEmptyParagraphStyle = current
                if text.length > 0 {
                    renumberNumberedLists()
                    let updatedScope = NSRange(
                        location: scope.location,
                        length: max(scope.length + text.length - lengthBefore, 0)
                    )
                    applyChecklistDecoration(in: updatedScope)
                }
            } else {
                let updatedParagraph = YQParagraphEditing.paragraphRange(in: text, at: min(paragraph.location, text.length))
                if isTrailingEmptyParagraph(updatedParagraph) {
                    trailingEmptyParagraphStyle = current
                } else {
                    apply(current, to: updatedParagraph)
                }
                renumberNumberedLists()
                let updatedScope = NSRange(
                    location: scope.location,
                    length: max(scope.length + text.length - lengthBefore, 0)
                )
                applyChecklistDecoration(in: updatedScope)
            }
            recordEdit(scope: scope, beforeText: beforeText, lengthBefore: lengthBefore)
            return min(paragraph.location, text.length)
        }
    }

    /// 清单行首按退格时调用：保留既有公开方法名，内部转发至统一的列表前缀退格逻辑。
    @discardableResult
    public func exitChecklist(in range: NSRange) -> Int {
        let safe = safeRange(range)
        let paragraph = YQParagraphEditing.paragraphRange(in: text, at: safe.location)
        guard style(at: paragraph.location).listKind == .checklist else { return safe.location }
        return handleListPrefixBackspace(in: range)
    }

    /// 跨段删除/粘贴后的列表结构自愈：补齐缺失前缀、剥离孤立前缀并重算编号列表。
    @discardableResult
    func repairListIntegrity(in range: NSRange) -> Bool {
        performStorageEdit {
            guard text.length > 0 else { return false }
            let paragraphs = YQParagraphEditing.paragraphRanges(in: text, intersecting: safeRange(range))
            var repaired = false
            for paragraph in paragraphs.reversed() {
                guard paragraph.location < text.length else { continue }
                let current = style(at: paragraph.location)
                let markerLength = YQParagraphEditing.listMarkerLength(in: text, paragraph: paragraph)
                if current.listKind != .none, markerLength == 0 {
                    ensureListMarker(in: paragraph, style: current)
                    repaired = true
                } else if current.listKind == .none, markerLength > 0 {
                    removeListMarker(in: safeRange(paragraph))
                    repaired = true
                } else if current.listKind == .checklist,
                          YQParagraphEditing.checklistMarkerLength(in: text, paragraph: paragraph) == 0
                {
                    removeListMarker(in: safeRange(paragraph))
                    ensureListMarker(in: paragraph, style: current)
                    repaired = true
                }
                // 清理正文区域意外泄漏的 listMarker 标记（例如从前缀处拷贝属性插入文字）。
                let latestParagraph = safeRange(YQParagraphEditing.paragraphRange(in: text, at: min(paragraph.location, text.length)))
                let latestMarkerLength = YQParagraphEditing.listMarkerLength(in: text, paragraph: latestParagraph)
                let bodyStart = min(latestParagraph.location + latestMarkerLength, text.length)
                let bodyLength = max(latestParagraph.location + latestParagraph.length - bodyStart, 0)
                if bodyLength > 0 {
                    let bodyRange = NSRange(location: bodyStart, length: bodyLength)
                    text.enumerateAttribute(YQTextAttribute.listMarker, in: bodyRange, options: []) { value, runRange, _ in
                        if value != nil {
                            text.removeAttribute(YQTextAttribute.listMarker, range: runRange)
                            repaired = true
                        }
                    }
                }
            }
            if renumberNumberedLists() {
                repaired = true
            }
            if repaired {
                applyChecklistDecoration(in: safeRange(range))
            }
            return repaired
        }
    }

    // MARK: - 图片

    /// 在选区插入 `UIImage`（独占一段）；无原始文件时才走此路径。返回插入后的光标位置。
    @discardableResult
    public func insertImage(_ image: UIImage, at range: NSRange, maxWidth: CGFloat) -> Int {
        let pixelSize = CGSize(
            width: max(image.size.width * image.scale, 1),
            height: max(image.size.height * image.scale, 1)
        )
        guard let source = YQImageDataSource.encoded(from: image) else {
            return safeRange(range).location
        }
        let contentType = ImageMetadata.geometry(of: source)?.contentType ?? ImageMetadata.fallbackFileType(for: source)
        return insertImage(
            source: source,
            pixelSize: pixelSize,
            contentType: contentType,
            at: range,
            maxWidth: maxWidth
        ).caret
    }

    /// 用本地磁盘文件 URL 插入图片（推荐）：元数据、缩略图与原图均按需流式读取。
    @discardableResult
    public func insertImage(
        fileURL: URL,
        at range: NSRange,
        maxWidth: CGFloat
    ) -> Int {
        insertImage(source: .file(fileURL), at: range, maxWidth: maxWidth)
    }

    /// 用原始压缩数据插入图片，避免再次编码原图。
    @discardableResult
    public func insertImage(
        originalData: Data,
        at range: NSRange,
        maxWidth: CGFloat
    ) -> Int {
        insertImage(source: .data(originalData), at: range, maxWidth: maxWidth)
    }

    /// 用统一数据源插入图片（支持 `.file` / `.data` / `.provider`）。
    @discardableResult
    public func insertImage(
        source: YQImageDataSource,
        at range: NSRange,
        maxWidth: CGFloat
    ) -> Int {
        insertImageReturningAttachment(source: source, at: range, maxWidth: maxWidth).caret
    }

    /// 供视图层在 O(1) 内拿到刚插入的图片附件，避免插入前后全篇扫描做差集。
    func insertImageReturningAttachment(
        source: YQImageDataSource,
        at range: NSRange,
        maxWidth: CGFloat
    ) -> (caret: Int, attachment: ImageAttachment?) {
        guard let geometry = ImageMetadata.geometry(of: source) else {
            EditorLogger.image.warning("插入图片失败：无法读取图片元数据")
            return (safeRange(range).location, nil)
        }
        return insertImage(
            source: source,
            pixelSize: geometry.pixelSize,
            contentType: geometry.contentType,
            at: range,
            maxWidth: maxWidth
        )
    }

    /// 图片插入的共用路径：先建立纯模型附件，缩略图由进入视口的 `ImageAttachmentView` 懒加载。
    private func insertImage(
        source: YQImageDataSource,
        pixelSize: CGSize,
        contentType: String,
        at range: NSRange,
        maxWidth: CGFloat
    ) -> (caret: Int, attachment: ImageAttachment?) {
        performStorageEdit {
            let content = YQImageContent(
                source: source,
                pixelSize: pixelSize,
                contentType: contentType
            )
            let attachment = ImageAttachment(
                content: content,
                thumbnailMaxPixelDimension: theme.maxImageThumbnailPixelDimension
            )
            // 无视图上下文或首次插入时保留一个与当前宽度一致的纯几何初值，不触发解码；
            // 真实布局由 `attachmentBounds(for:...)` 即时协商。
            if maxWidth.isFinite, maxWidth > 0 {
                attachment.bounds = attachment.displayBounds(fittingWidth: maxWidth)
            }

            let safe = safeRange(range)
            let scope = affectedScope(for: safe)
            let beforeText = text.attributedSubstring(from: scope)
            let lengthBefore = text.length
            // 图片独占一段：除非光标已在行首，否则先断开当前段落。
            let needsLeadingNewline = safe.location > 0
                && (text.string as NSString).character(at: safe.location - 1) != 0x0A
            let payload = NSMutableAttributedString()
            if needsLeadingNewline {
                payload.append(NSAttributedString(string: "\n"))
            }
            let leadingLength = payload.length
            payload.append(NSAttributedString(attachment: attachment))
            payload.append(NSAttributedString(string: "\n"))
            text.replaceCharacters(in: safe, with: payload)

            let imageParagraph = YQParagraphEditing.paragraphRange(in: text, at: safe.location + leadingLength)
            var style = YQParagraphStyle(textStyle: style(at: imageParagraph.location).textStyle)
            style.listKind = .none
            apply(style, to: imageParagraph)

            let caret = safe.location + payload.length
            recordEdit(scope: scope, beforeText: beforeText, lengthBefore: lengthBefore)
            return (min(caret, text.length), attachment)
        }
    }

    /// 撤销/重做专用：把一段内容原地换回此前记录的样子（内容已是规范化结果，不再 normalize）。
    public func replace(_ range: NSRange, with attributedString: NSAttributedString) {
        trailingEmptyParagraphStyle = .body
        performStorageEdit {
            text.replaceCharacters(in: safeRange(range), with: attributedString)
        }
    }

    private func newlineAttributes(for style: YQParagraphStyle) -> [NSAttributedString.Key: Any] {
        [
            YQTextAttribute.paragraphStyle: style.encoded,
            .paragraphStyle: YQParagraphEditing.makeParagraphStyle(for: style, theme: theme),
            .font: theme.font(for: style.textStyle, contentSizeCategory: contentSizeCategory),
            .foregroundColor: theme.textColor,
        ]
    }

    // MARK: - 内部

    /// 命令的改动必须落在由 `scope` 推导出的段落并集内，否则撤销会漏内容；
    /// 新增跨段落的批量命令时，按改动并集传 `scope`。
    private func performChange(
        in scope: NSRange,
        expandingNumberedList: Bool = false,
        _ body: (YQEditorSession) -> Void
    ) {
        performStorageEdit {
            let affected = affectedScope(for: scope, expandingNumberedList: expandingNumberedList)
            let beforeText = text.attributedSubstring(from: affected)
            let lengthBefore = text.length
            body(self)
            // 段落样式可能刚变过（如退出清单），只在本范围内重算勾选装饰。
            applyChecklistDecoration(in: NSRange(location: affected.location, length: max(affected.length + text.length - lengthBefore, 0)))
            recordEdit(scope: affected, beforeText: beforeText, lengthBefore: lengthBefore)
        }
    }

    private func recordEdit(scope: NSRange, beforeText: NSAttributedString, lengthBefore: Int) {
        let delta = text.length - lengthBefore
        let after = safeRange(NSRange(location: scope.location, length: max(scope.length + delta, 0)))
        // 无实际改动的命令不产出撤销记录，避免撤销栈中混入“空步骤”。
        if delta == 0,
           after.length == beforeText.length,
           text.attributedSubstring(from: after).isEqual(to: beforeText)
        {
            lastEdit = nil
            return
        }
        lastEdit = TextEdit(
            before: scope,
            beforeText: beforeText,
            after: after
        )
    }

    /// 命令作用范围 → 它覆盖到的段落并集。
    /// 当 `expandingNumberedList` 为 true 时，向后延伸覆盖后续连续的列表段落，
    /// 确保编号重排后的所有段落都被纳入单次撤销/重做快照。
    private func affectedScope(for range: NSRange, expandingNumberedList: Bool = false) -> NSRange {
        let safe = safeRange(range)
        let paragraphs = YQParagraphEditing.paragraphRanges(in: text, intersecting: safe)
        guard let first = paragraphs.first, let last = paragraphs.last else { return safe }
        let start = min(first.location, safe.location)
        var end = max(last.location + last.length, safe.location + safe.length)

        if expandingNumberedList, end < text.length {
            var cursor = end
            while cursor < text.length {
                let nextParagraph = YQParagraphEditing.paragraphRange(in: text, at: cursor)
                guard nextParagraph.length > 0 else { break }
                let nextStyle = YQParagraphEditing.style(in: text, at: nextParagraph.location)
                if nextStyle.listKind == .none {
                    break
                }
                end = max(end, nextParagraph.location + nextParagraph.length)
                let nextCursor = nextParagraph.location + nextParagraph.length
                if nextCursor <= cursor { break }
                cursor = nextCursor
            }
        }
        return NSRange(location: start, length: max(min(end, text.length) - start, 0))
    }

    func safeRange(_ range: NSRange) -> NSRange {
        let location = min(max(range.location, 0), text.length)
        let length = min(max(range.length, 0), text.length - location)
        return NSRange(location: location, length: length)
    }

    private func apply(_ style: YQParagraphStyle, to paragraph: NSRange) {
        let target = YQParagraphEditing.writableRange(for: safeRange(paragraph), in: text)
        guard target.length > 0 else { return }
        text.addAttribute(YQTextAttribute.paragraphStyle, value: style.encoded, range: target)
        let paragraphStyle = YQParagraphEditing.makeParagraphStyle(for: style, theme: theme)
        text.addAttribute(.paragraphStyle, value: paragraphStyle, range: target)
    }

    /// 返回剥离列表前缀（符号/编号/清单附件 + 制表符）后的段落正文内容，用于判断空列表项。
    private func paragraphContent(in paragraph: NSRange) -> String {
        let safe = safeRange(paragraph)
        let markerLength = YQParagraphEditing.listMarkerLength(in: text, paragraph: safe)
        let bodyLocation = min(safe.location + markerLength, text.length)
        let bodyLength = max(safe.location + safe.length - bodyLocation, 0)
        guard bodyLength > 0 else { return "" }
        return text.attributedSubstring(from: NSRange(location: bodyLocation, length: bodyLength)).string
            .replacingOccurrences(of: "\u{FFFC}", with: "")
    }

    /// 统一保证段落行首具备与 `style.listKind` 匹配的显式列表前缀，返回新插入的字符数（原地同步返回 0）。
    @discardableResult
    private func ensureListMarker(in paragraph: NSRange, style: YQParagraphStyle) -> Int {
        let target = safeRange(paragraph)
        switch style.listKind {
        case .none:
            return 0
        case .checklist:
            // 若原本是文本列表前缀（•\t / –\t / 1.\t），先剥离再插入清单圆点附件。
            if YQParagraphEditing.checklistMarkerLength(in: text, paragraph: target) == 0,
               YQParagraphEditing.listMarkerLength(in: text, paragraph: target) > 0
            {
                removeListMarker(in: target)
            }
            let refreshed = safeRange(YQParagraphEditing.paragraphRange(in: text, at: min(target.location, text.length)))
            return ensureChecklistMarker(in: refreshed, style: style)
        case .bulleted, .dashed, .numbered:
            // 若原本是清单圆点，先移除清单附件。
            if YQParagraphEditing.checklistMarkerLength(in: text, paragraph: target) > 0 {
                removeChecklistMarker(in: target)
            }
            let refreshed = safeRange(YQParagraphEditing.paragraphRange(in: text, at: min(target.location, text.length)))
            let existingLength = YQParagraphEditing.listMarkerLength(in: text, paragraph: refreshed)
            let expectedPrefix = defaultTextListPrefix(for: style.listKind)

            if existingLength > 0 {
                let existingRange = NSRange(location: refreshed.location, length: existingLength)
                let existingString = (text.string as NSString).substring(with: existingRange)
                let matchesKind: Bool = switch style.listKind {
                case .bulleted: existingString == "•\t"
                case .dashed: existingString == "–\t"
                case .numbered: isNumberedMarkerPrefix(existingString)
                case .none, .checklist: false
                }
                if matchesKind {
                    text.addAttributes(textListMarkerAttributes(for: style), range: existingRange)
                    return 0
                }
                text.deleteCharacters(in: existingRange)
            }

            let insertLocation = min(refreshed.location, text.length)
            let marker = NSAttributedString(
                string: expectedPrefix,
                attributes: textListMarkerAttributes(for: style)
            )
            text.insert(marker, at: insertLocation)
            return marker.length
        }
    }

    private func defaultTextListPrefix(for kind: YQParagraphStyle.ListKind) -> String {
        switch kind {
        case .bulleted: "•\t"
        case .dashed: "–\t"
        case .numbered: "1.\t"
        case .none, .checklist: ""
        }
    }

    private func isNumberedMarkerPrefix(_ prefix: String) -> Bool {
        guard prefix.hasSuffix(".\t") else { return false }
        let digits = prefix.dropLast(2)
        return !digits.isEmpty && digits.allSatisfy(\.isASCII) && digits.allSatisfy(\.isNumber)
    }

    private func textListMarkerAttributes(for style: YQParagraphStyle) -> [NSAttributedString.Key: Any] {
        [
            YQTextAttribute.listMarker: true,
            YQTextAttribute.paragraphStyle: style.encoded,
            .paragraphStyle: YQParagraphEditing.makeParagraphStyle(for: style, theme: theme),
            .font: theme.font(for: style.textStyle, contentSizeCategory: contentSizeCategory),
            .foregroundColor: theme.textColor,
        ]
    }

    /// 移除段落行首的任意显式列表前缀（清单圆点或文本符号/编号），不动正文与行首图片。
    private func removeListMarker(in range: NSRange) {
        let safe = safeRange(range)
        let length = YQParagraphEditing.listMarkerLength(in: text, paragraph: safe)
        guard length > 0 else { return }
        text.deleteCharacters(in: NSRange(location: safe.location, length: min(length, safe.length)))
    }

    private func syncListMarker(style: YQParagraphStyle, in paragraph: NSRange) {
        if style.listKind == .none {
            removeListMarker(in: safeRange(paragraph))
        } else {
            ensureListMarker(in: paragraph, style: style)
        }
    }

    /// 按缩进层级重算全篇编号列表序号（例如 1. → 缩进子项 1.、2. → 退缩进回 2.），
    /// 采用“正向计算、倒序替换”避免数字位数变化（如 9. → 10.）引起后续段落偏移。
    @discardableResult
    private func renumberNumberedLists() -> Bool {
        guard text.length > 0 else { return false }
        let paragraphs = YQParagraphEditing.paragraphRanges(in: text)
        var countersByIndent: [Int: Int] = [:]
        var plan: [(paragraph: NSRange, style: YQParagraphStyle, expectedPrefix: String)] = []

        for paragraph in paragraphs {
            guard paragraph.location < text.length else { continue }
            let style = YQParagraphEditing.style(in: text, at: paragraph.location)
            switch style.listKind {
            case .numbered:
                // 进入较浅层级时，清零更深层级的子计数器，确保下一段子列表从 1. 重新开始。
                countersByIndent = countersByIndent.filter { $0.key <= style.indentLevel }
                let nextIndex = (countersByIndent[style.indentLevel] ?? 0) + 1
                countersByIndent[style.indentLevel] = nextIndex
                plan.append((paragraph, style, "\(nextIndex).\t"))
            case .none:
                countersByIndent.removeAll()
            case .bulleted, .dashed, .checklist:
                if style.indentLevel == 0 {
                    countersByIndent.removeAll()
                } else {
                    countersByIndent = countersByIndent.filter { $0.key < style.indentLevel }
                }
            }
        }

        var changed = false
        for item in plan.reversed() {
            let safe = safeRange(item.paragraph)
            let markerLength = YQParagraphEditing.listMarkerLength(in: text, paragraph: safe)
            let currentPrefix = markerLength > 0
                ? (text.string as NSString).substring(with: NSRange(location: safe.location, length: markerLength))
                : ""
            if currentPrefix != item.expectedPrefix {
                let replacement = NSAttributedString(
                    string: item.expectedPrefix,
                    attributes: textListMarkerAttributes(for: item.style)
                )
                text.replaceCharacters(
                    in: NSRange(location: safe.location, length: markerLength),
                    with: replacement
                )
                changed = true
            }
        }
        return changed
    }

    /// 保证清单段落行首有圆点与制表符，返回标记占用的长度；已存在同状态标记时返回 0。
    @discardableResult
    private func ensureChecklistMarker(in paragraph: NSRange, style: YQParagraphStyle) -> Int {
        let target = safeRange(paragraph)
        let state = style.checklistState ?? .unchecked
        if target.length > 0, let attachment = text.attribute(.attachment, at: target.location, effectiveRange: nil) {
            if let existing = attachment as? ChecklistAttachment, existing.state == state {
                return 0
            }
            // RTFD 往返后清单圆点会退化成普通图片附件，这里统一换成自绘圆点。
            removeChecklistMarker(in: target)
        }
        guard target.location <= text.length else { return 0 }
        let marker = NSMutableAttributedString(attachment: ChecklistAttachment(state: state, theme: theme))
        marker.append(NSAttributedString(string: "\t"))
        marker.addAttributes(
            [
                YQTextAttribute.paragraphStyle: style.encoded,
                .paragraphStyle: YQParagraphEditing.makeParagraphStyle(for: style, theme: theme),
            ],
            range: NSRange(location: 0, length: marker.length)
        )
        text.insert(marker, at: target.location)
        return marker.length
    }

    /// 只删除清单圆点（自绘或 RTFD 往返后退化的小图附件），不动行首图片。
    private func removeChecklistMarker(in range: NSRange) {
        guard range.length > 0, let attachment = text.attribute(.attachment, at: range.location, effectiveRange: nil) as? NSTextAttachment
        else { return }
        if attachment is ImageAttachment {
            return
        }
        if !(attachment is ChecklistAttachment), attachment.bounds.width > 24 || attachment.bounds.height > 24 {
            return
        }
        var length = 1
        if range.length > 1, (text.string as NSString).character(at: range.location + 1) == 0x09 {
            length = 2
        }
        text.deleteCharacters(in: NSRange(location: range.location, length: min(length, range.length)))
    }

    /// 已勾选的清单段落追加删除线与次要色；只重算落在 `range` 内的段落。
    private func applyChecklistDecoration(in range: NSRange) {
        for paragraph in YQParagraphEditing.paragraphRanges(in: text, intersecting: range) {
            applyChecklistDecoration(inParagraph: paragraph)
        }
    }

    private func applyChecklistDecoration() {
        for paragraph in YQParagraphEditing.paragraphRanges(in: text) {
            applyChecklistDecoration(inParagraph: paragraph)
        }
    }

    /// 清单染色只改主题色；用户自选的文字色要原样留着。
    private func isThemedColor(_ color: UIColor?) -> Bool {
        color == nil
            || color?.isEqual(theme.textColor) == true
            || color?.isEqual(theme.secondaryTextColor) == true
    }

    private func applyChecklistDecoration(inParagraph paragraph: NSRange) {
        let target = safeRange(paragraph)
        guard target.length > 0 else { return }
        let style = YQParagraphEditing.style(in: text, at: target.location)
        let checked = style.listKind == .checklist && (style.checklistState ?? .unchecked) == .checked
        var offset = target.location
        while offset < target.location + target.length {
            var run = NSRange(location: offset, length: 0)
            let attributes = text.attributes(at: offset, effectiveRange: &run)
            let runRange = NSIntersectionRange(run, target)
            if attributes[.attachment] == nil, attributes[YQTextAttribute.listMarker] == nil, runRange.length > 0 {
                let decorated = attributes[YQTextAttribute.checklistStrike] != nil
                let struck = ((attributes[.strikethroughStyle] as? Int) ?? 0) != 0
                if checked {
                    // 已有手写删除线时只染色、不打标记，取消勾选才不会误删它。
                    if !struck || decorated {
                        text.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: runRange)
                        text.addAttribute(YQTextAttribute.checklistStrike, value: true, range: runRange)
                    }
                    if isThemedColor(attributes[.foregroundColor] as? UIColor) {
                        text.addAttribute(.foregroundColor, value: theme.secondaryTextColor, range: runRange)
                    }
                } else {
                    if decorated {
                        text.removeAttribute(.strikethroughStyle, range: runRange)
                        text.removeAttribute(YQTextAttribute.checklistStrike, range: runRange)
                    }
                    if isThemedColor(attributes[.foregroundColor] as? UIColor) {
                        text.addAttribute(.foregroundColor, value: theme.textColor, range: runRange)
                    }
                }
            }
            offset = max(runRange.location + runRange.length, offset + 1)
        }
    }

    /// 换肤后重建清单圆点并刷新文本列表前缀的主题色与字体。
    func rebuildChecklistMarkers() {
        performStorageEdit {
            guard text.length > 0 else { return }
            for paragraph in YQParagraphEditing.paragraphRanges(in: text).reversed() {
                let style = YQParagraphEditing.style(in: text, at: paragraph.location)
                if style.listKind == .checklist {
                    removeChecklistMarker(in: safeRange(YQParagraphEditing.paragraphRange(in: text, at: paragraph.location)))
                } else if style.listKind != .none {
                    let safe = safeRange(paragraph)
                    let markerLength = YQParagraphEditing.listMarkerLength(in: text, paragraph: safe)
                    if markerLength > 0 {
                        text.addAttributes(
                            textListMarkerAttributes(for: style),
                            range: NSRange(location: safe.location, length: markerLength)
                        )
                    }
                }
            }
        }
    }
}
