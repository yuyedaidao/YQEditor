import UIKit

/// 段落级编辑：全部为对 `NSMutableAttributedString` 的纯操作，不依赖 UI，可直接单测。
public enum YQParagraphEditing {
    /// 行内强调。
    public enum Emphasis: String, CaseIterable, Sendable {
        case bold, italic, underline, strikethrough, highlight
    }

    // MARK: - 读取

    /// 文本按段落切分（尾随换行归入所在段落；末尾空段落保留）。
    public static func paragraphRanges(in text: NSAttributedString) -> [NSRange] {
        let string = text.string as NSString
        guard string.length > 0 else { return [NSRange(location: 0, length: 0)] }
        var ranges: [NSRange] = []
        var location = 0
        while location < string.length {
            let range = string.paragraphRange(for: NSRange(location: location, length: 0))
            ranges.append(range)
            location = range.location + range.length
        }
        if string.hasSuffix("\n") {
            ranges.append(NSRange(location: string.length, length: 0))
        }
        return ranges
    }

    public static func paragraphRange(in text: NSAttributedString, at index: Int) -> NSRange {
        let string = text.string as NSString
        guard string.length > 0 else { return NSRange(location: 0, length: 0) }
        let clamped = min(max(index, 0), string.length)
        // 文末空段落只在以换行结尾时存在；否则末尾光标属于最后一段。
        if clamped == string.length, string.hasSuffix("\n") {
            return NSRange(location: clamped, length: 0)
        }
        return string.paragraphRange(for: NSRange(location: min(clamped, string.length - 1), length: 0))
    }

    /// 覆盖 `range` 的全部段落：只从选区起点所在段向后扫描到选区终点，复杂度 O(K)。
    public static func paragraphRanges(in text: NSAttributedString, intersecting range: NSRange) -> [NSRange] {
        let string = text.string as NSString
        guard string.length > 0 else { return [NSRange(location: 0, length: 0)] }
        let startLocation = min(max(range.location, 0), string.length)
        let clampedLength = min(max(range.length, 0), string.length - startLocation)
        // 零长选区（光标）只属于所在的那一段：闭区间判据会把段落交界处的两段都命中。
        if clampedLength == 0 {
            return [paragraphRange(in: text, at: startLocation)]
        }

        let endLocation = startLocation + clampedLength
        var ranges: [NSRange] = []
        var location = paragraphRange(in: text, at: startLocation).location
        while location < endLocation, location < string.length {
            let paragraph = string.paragraphRange(for: NSRange(location: location, length: 0))
            ranges.append(paragraph)
            let next = paragraph.location + paragraph.length
            guard next > location else { break }
            location = next
        }
        return ranges
    }

    /// 计算清单段落行首前缀（圆点 + 可选制表符）占用的 UTF-16 长度；非清单或无圆点时返回 0。
    public static func checklistMarkerLength(in text: NSAttributedString, paragraph: NSRange) -> Int {
        guard paragraph.length > 0, paragraph.location < text.length, text.attribute(.attachment, at: paragraph.location, effectiveRange: nil) is ChecklistAttachment else {
            return 0
        }
        if paragraph.length > 1,
           paragraph.location + 1 < text.length,
           (text.string as NSString).character(at: paragraph.location + 1) == 0x09
        {
            return 2
        }
        return 1
    }

    /// 统一计算任意列表段落行首派生前缀占用的 UTF-16 长度（涵盖核对清单附件前缀与 `•\t` / `–\t` / `1.\t` 文本前缀）。
    public static func listMarkerLength(in text: NSAttributedString, paragraph: NSRange) -> Int {
        guard paragraph.length > 0, paragraph.location < text.length else { return 0 }
        let checklistLength = checklistMarkerLength(in: text, paragraph: paragraph)
        if checklistLength > 0 {
            return checklistLength
        }
        var effectiveRange = NSRange(location: NSNotFound, length: 0)
        guard text.attribute(YQTextAttribute.listMarker, at: paragraph.location, effectiveRange: &effectiveRange) != nil else {
            return 0
        }
        let clipped = NSIntersectionRange(effectiveRange, paragraph)
        guard clipped.location == paragraph.location, clipped.length > 0 else { return 0 }
        let string = text.string as NSString
        var length = clipped.length
        // 严禁把段尾换行符计入前缀长度。
        while length > 0, string.character(at: paragraph.location + length - 1) == 0x0A {
            length -= 1
        }
        // 文本列表前缀始终在首个制表符（\t）处结束，防止外部拷贝属性误把正文吞入前缀。
        for offset in 0 ..< length {
            if string.character(at: paragraph.location + offset) == 0x09 {
                return offset + 1
            }
        }
        return length
    }

    /// 段落样式以「段落起点」为准；文末 0 字符空段在纯 `NSAttributedString` 层无实体字符，默认返回 `.body`
    /// （运行期由 `YQEditorSession.trailingEmptyParagraphStyle` 独立托管，绝不回读前一个空行的唯一 `\n`）。
    public static func style(in text: NSAttributedString, at index: Int) -> YQParagraphStyle {
        guard text.length > 0 else { return .body }
        let paragraph = paragraphRange(in: text, at: index)
        guard paragraph.length > 0, paragraph.location < text.length else { return .body }
        guard let encoded = text.attribute(YQTextAttribute.paragraphStyle, at: paragraph.location, effectiveRange: nil) as? String
        else { return .body }
        return YQParagraphStyle(encoded: encoded)
    }

    // MARK: - 写入

    /// 段落属性的写入范围：不含段尾换行（换行不承载下一段样式）；
    /// 文末 0 字符空段返回空范围（`length == 0`），严禁回退借写前一个 `\n` 以免污染上一行空白行。
    public static func writableRange(for paragraph: NSRange, in text: NSAttributedString) -> NSRange {
        let length = text.length
        guard length > 0 else { return NSRange(location: 0, length: 0) }
        let start = min(max(paragraph.location, 0), length)
        let end = min(max(paragraph.location + paragraph.length, 0), length)
        guard end > start else {
            return NSRange(location: start, length: 0)
        }
        var truncated = end
        if truncated - start > 1, (text.string as NSString).character(at: truncated - 1) == 0x0A {
            truncated -= 1
        }
        return NSRange(location: start, length: truncated - start)
    }

    /// 段落属性（样式、缩进、列表），保留既有字体。
    public static func applyParagraphStyle(
        _ style: YQParagraphStyle,
        to text: NSMutableAttributedString,
        range: NSRange,
        theme: YQEditorTheme
    ) {
        for paragraph in paragraphRanges(in: text, intersecting: range) where paragraph.location <= text.length {
            let target = writableRange(for: paragraph, in: text)
            text.addAttributes(
                [YQTextAttribute.paragraphStyle: style.encoded],
                range: target
            )
            text.addAttribute(.paragraphStyle, value: makeParagraphStyle(for: style, theme: theme), range: target)
        }
    }

    public static func applyFont(
        _ textStyle: YQParagraphStyle.TextStyle,
        to text: NSMutableAttributedString,
        range: NSRange,
        theme: YQEditorTheme,
        contentSizeCategory: UIContentSizeCategory
    ) {
        let font = theme.font(for: textStyle, contentSizeCategory: contentSizeCategory)
        text.enumerateAttributes(in: range, options: []) { attributes, runRange, _ in
            guard attributes[.attachment] == nil else { return }
            if attributes[YQTextAttribute.listMarker] != nil {
                // 列表前缀跟随段落样式与 Dynamic Type 缩放，但不携带行内斜体 trait。
                text.addAttribute(.font, value: font, range: runRange)
                return
            }
            var newFont = font
            // 切换段落样式时一律采用目标样式的默认字重（如标题→正文恢复常规体、正文→标题变为半粗体），
            // 仅保留斜体 trait；下划线/删除线/高亮/文字颜色由各自属性键天然保留。
            if let existing = attributes[.font] as? UIFont,
               existing.fontDescriptor.symbolicTraits.contains(.traitItalic)
            {
                newFont = fontByUpdatingEmphasis(font, emphasis: .italic, enabled: true)
            }
            text.addAttribute(.font, value: newFont, range: runRange)
        }
    }

    /// 应用 `NSParagraphStyle`：统一四类列表的悬挂缩进与制表位，不再依赖 `NSTextList` 以免空行漏绘或双符号。
    public static func makeParagraphStyle(for style: YQParagraphStyle, theme: YQEditorTheme) -> NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        let level = CGFloat(style.indentLevel) * theme.listIndentPerLevel
        paragraph.lineSpacing = 2

        if style.listKind != .none {
            // 编号列表预留略宽的制表位（至少 28pt）以稳妥容纳两位数编号（如 `10.`）。
            let markerGap = style.listKind == .numbered ? max(theme.listMarkerGap, 28) : theme.listMarkerGap
            paragraph.firstLineHeadIndent = level
            paragraph.headIndent = level + markerGap
            paragraph.tabStops = [NSTextTab(textAlignment: .left, location: level + markerGap)]
        } else {
            paragraph.firstLineHeadIndent = level
            paragraph.headIndent = level
        }
        return paragraph
    }

    // MARK: - 行内强调

    public static func hasEmphasis(_ emphasis: Emphasis, in text: NSAttributedString, range: NSRange) -> Bool {
        guard range.length > 0 else { return false }
        var hasContent = false
        var allSet = true
        text.enumerateAttributes(in: range, options: []) { attributes, _, stop in
            if attributes[.attachment] != nil || attributes[YQTextAttribute.listMarker] != nil {
                return
            }
            hasContent = true
            if !contains(emphasis: emphasis, attributes: attributes) {
                allSet = false
                stop.pointee = true
            }
        }
        return hasContent && allSet
    }

    public static func toggle(
        _ emphasis: Emphasis,
        in text: NSMutableAttributedString,
        range: NSRange,
        theme: YQEditorTheme
    ) {
        guard range.length > 0 else { return }
        let add = !hasEmphasis(emphasis, in: text, range: range)
        text.enumerateAttributes(in: range, options: []) { attributes, runRange, _ in
            guard attributes[.attachment] == nil, attributes[YQTextAttribute.listMarker] == nil else { return }
            switch emphasis {
            case .bold, .italic:
                let font = (attributes[.font] as? UIFont) ?? UIFont.systemFont(ofSize: 17)
                let updatedFont = fontByUpdatingEmphasis(font, emphasis: emphasis, enabled: add)
                text.addAttribute(.font, value: updatedFont, range: runRange)
            case .underline:
                if add {
                    text.addAttribute(
                        .underlineStyle,
                        value: NSUnderlineStyle.single.rawValue,
                        range: runRange
                    )
                } else {
                    text.removeAttribute(.underlineStyle, range: runRange)
                }
            case .strikethrough:
                if add {
                    text.addAttribute(
                        .strikethroughStyle,
                        value: NSUnderlineStyle.single.rawValue,
                        range: runRange
                    )
                } else {
                    text.removeAttribute(.strikethroughStyle, range: runRange)
                }
            case .highlight:
                if add {
                    text.addAttribute(
                        .textHighlightStyle,
                        value: NSAttributedString.TextHighlightStyle.default,
                        range: runRange
                    )
                    text.addAttribute(
                        .textHighlightColorScheme,
                        value: theme.defaultHighlightColor.textHighlightColorScheme,
                        range: runRange
                    )
                    text.removeAttribute(.backgroundColor, range: runRange)
                } else {
                    text.removeAttribute(.textHighlightStyle, range: runRange)
                    text.removeAttribute(.textHighlightColorScheme, range: runRange)
                    text.removeAttribute(.backgroundColor, range: runRange)
                }
            }
        }
    }

    /// 设置或清除指定范围的原生五色荧光笔（TextKit 2 `.textHighlightStyle` + `.textHighlightColorScheme`）。
    /// 自动跳过附件与显式列表前缀，且不修改 `.foregroundColor`，与自定义文字颜色正交共存。
    public static func setHighlight(
        _ color: YQHighlightColor?,
        in text: NSMutableAttributedString,
        range: NSRange
    ) {
        guard range.length > 0, range.location < text.length else { return }
        let safe = NSRange(location: max(range.location, 0), length: min(range.length, text.length - max(range.location, 0)))
        guard safe.length > 0 else { return }
        text.enumerateAttributes(in: safe, options: []) { attributes, runRange, _ in
            guard attributes[.attachment] == nil, attributes[YQTextAttribute.listMarker] == nil else { return }
            if let color {
                text.addAttribute(
                    .textHighlightStyle,
                    value: NSAttributedString.TextHighlightStyle.default,
                    range: runRange
                )
                text.addAttribute(
                    .textHighlightColorScheme,
                    value: color.textHighlightColorScheme,
                    range: runRange
                )
                // 清理旧版高亮遗留的固定背景色，交由 TextKit 2 原生渲染。
                text.removeAttribute(.backgroundColor, range: runRange)
            } else {
                text.removeAttribute(.textHighlightStyle, range: runRange)
                text.removeAttribute(.textHighlightColorScheme, range: runRange)
                text.removeAttribute(.backgroundColor, range: runRange)
            }
        }
    }

    /// 从属性字典解析当前荧光笔配色；兼容旧文档中的 `.backgroundColor`。
    public static func highlightColor(
        in attributes: [NSAttributedString.Key: Any],
        defaultColor: YQHighlightColor = .purple
    ) -> YQHighlightColor? {
        if attributes[.textHighlightStyle] != nil {
            if let scheme = attributes[.textHighlightColorScheme] as? NSAttributedString.TextHighlightColorScheme {
                return YQHighlightColor(textHighlightColorScheme: scheme, defaultColor: defaultColor) ?? defaultColor
            }
            return defaultColor
        }
        if attributes[.backgroundColor] != nil {
            return defaultColor
        }
        return nil
    }

    /// 读取选区统一生效的荧光笔配色；跳过附件与显式列表前缀，若选区内存在未高亮或多种配色则返回 `nil`。
    public static func highlightColor(
        in text: NSAttributedString,
        range: NSRange,
        defaultColor: YQHighlightColor = .purple
    ) -> YQHighlightColor? {
        guard range.length > 0, range.location >= 0, range.location < text.length else { return nil }
        let safe = NSRange(location: range.location, length: min(range.length, text.length - range.location))
        var resolved: YQHighlightColor?
        var hasContent = false
        var consistent = true
        text.enumerateAttributes(in: safe, options: []) { attributes, _, stop in
            guard attributes[.attachment] == nil, attributes[YQTextAttribute.listMarker] == nil else { return }
            hasContent = true
            guard let color = highlightColor(in: attributes, defaultColor: defaultColor) else {
                consistent = false
                stop.pointee = true
                return
            }
            if let existing = resolved, existing != color {
                consistent = false
                stop.pointee = true
                return
            }
            resolved = color
        }
        return hasContent && consistent ? resolved : nil
    }

    /// 在属性字典（如 `typingAttributes`）上应用或清除原生五色荧光笔。
    public static func applyingHighlight(
        _ color: YQHighlightColor?,
        to attributes: [NSAttributedString.Key: Any]
    ) -> [NSAttributedString.Key: Any] {
        var updated = attributes
        updated.removeValue(forKey: .backgroundColor)
        if let color {
            updated[.textHighlightStyle] = NSAttributedString.TextHighlightStyle.default
            updated[.textHighlightColorScheme] = color.textHighlightColorScheme
        } else {
            updated.removeValue(forKey: .textHighlightStyle)
            updated.removeValue(forKey: .textHighlightColorScheme)
        }
        return updated
    }

    /// 从属性字典读取当前生效的行内强调；默认忽略清单勾选派生的删除线，避免污染 `typingAttributes`。
    public static func emphases(
        in attributes: [NSAttributedString.Key: Any],
        excludingDerivedChecklistStrike: Bool = true
    ) -> Set<Emphasis> {
        var result: Set<Emphasis> = []
        for emphasis in Emphasis.allCases {
            if emphasis == .strikethrough,
               excludingDerivedChecklistStrike,
               attributes[YQTextAttribute.checklistStrike] != nil
            {
                continue
            }
            if contains(emphasis: emphasis, attributes: attributes) {
                result.insert(emphasis)
            }
        }
        return result
    }

    /// 在属性字典（如 `typingAttributes`）上开关指定行内强调，返回更新后的副本。
    public static func applying(
        _ emphasis: Emphasis,
        enabled: Bool,
        to attributes: [NSAttributedString.Key: Any],
        theme: YQEditorTheme
    ) -> [NSAttributedString.Key: Any] {
        var updated = attributes
        switch emphasis {
        case .bold, .italic:
            let font = (updated[.font] as? UIFont) ?? UIFont.systemFont(ofSize: 17)
            updated[.font] = fontByUpdatingEmphasis(font, emphasis: emphasis, enabled: enabled)
        case .underline:
            if enabled {
                updated[.underlineStyle] = NSUnderlineStyle.single.rawValue
            } else {
                updated.removeValue(forKey: .underlineStyle)
            }
        case .strikethrough:
            updated.removeValue(forKey: YQTextAttribute.checklistStrike)
            if enabled {
                updated[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            } else {
                updated.removeValue(forKey: .strikethroughStyle)
            }
        case .highlight:
            return applyingHighlight(enabled ? theme.defaultHighlightColor : nil, to: updated)
        }
        return updated
    }

    /// 安全切换字体的粗体或斜体状态，兼容 `.semibold` 系统字体取消粗体回落到 `.regular` 的场景。
    static func fontByUpdatingEmphasis(
        _ font: UIFont,
        emphasis: Emphasis,
        enabled: Bool
    ) -> UIFont {
        let trait: UIFontDescriptor.SymbolicTraits = emphasis == .bold ? .traitBold : .traitItalic
        var traits = font.fontDescriptor.symbolicTraits
        if enabled {
            traits.insert(trait)
        } else {
            traits.remove(trait)
        }
        if let descriptor = font.fontDescriptor.withSymbolicTraits(traits) {
            let candidate = UIFont(descriptor: descriptor, size: font.pointSize)
            if candidate.fontDescriptor.symbolicTraits.contains(trait) == enabled {
                return candidate
            }
        }
        // 部分带 weight 属性的 `.semibold` 系统字体仅靠 `withSymbolicTraits` 可能清不掉粗体，
        // 显式按原字号与等宽特征重建常规体并保留斜体。
        if emphasis == .bold, !enabled {
            let isMonospaced = font.fontDescriptor.symbolicTraits.contains(.traitMonoSpace)
            let regularBase: UIFont = isMonospaced
                ? .monospacedSystemFont(ofSize: font.pointSize, weight: .regular)
                : .systemFont(ofSize: font.pointSize, weight: .regular)
            if traits.contains(.traitItalic),
               let italicDescriptor = regularBase.fontDescriptor.withSymbolicTraits(.traitItalic)
            {
                return UIFont(descriptor: italicDescriptor, size: font.pointSize)
            }
            return regularBase
        }
        return font
    }

    private static func contains(emphasis: Emphasis, attributes: [NSAttributedString.Key: Any]) -> Bool {
        switch emphasis {
        case .bold, .italic:
            guard let font = attributes[.font] as? UIFont else { return false }
            let trait: UIFontDescriptor.SymbolicTraits = emphasis == .bold ? .traitBold : .traitItalic
            return font.fontDescriptor.symbolicTraits.contains(trait)
        case .underline:
            return ((attributes[.underlineStyle] as? Int) ?? 0) != 0
        case .strikethrough:
            return ((attributes[.strikethroughStyle] as? Int) ?? 0) != 0
        case .highlight:
            return attributes[.textHighlightStyle] != nil || attributes[.backgroundColor] != nil
        }
    }
}
