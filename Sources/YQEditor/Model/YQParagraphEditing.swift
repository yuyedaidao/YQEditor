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
        guard paragraph.length > 0, paragraph.location < text.length else { return 0 }
        guard text.attribute(.attachment, at: paragraph.location, effectiveRange: nil) is ChecklistAttachment else {
            return 0
        }
        if paragraph.length > 1,
           paragraph.location + 1 < text.length,
           (text.string as NSString).character(at: paragraph.location + 1) == 0x09 {
            return 2
        }
        return 1
    }

    /// 段落样式以「段落起点」为准：段尾换行承载的是下一段（空段）的样式。
    public static func style(in text: NSAttributedString, at index: Int) -> YQParagraphStyle {
        guard text.length > 0 else { return .body }
        let paragraph = paragraphRange(in: text, at: index)
        let location = min(paragraph.location, text.length - 1)
        guard let encoded = text.attribute(YQTextAttribute.paragraphStyle, at: location, effectiveRange: nil) as? String
        else { return .body }
        return YQParagraphStyle(encoded: encoded)
    }

    // MARK: - 写入

    /// 段落属性的写入范围：不含段尾换行（换行不承载本段样式）；
    /// 空段落（含文末空段）没有字符可写，改写到它前面的那个换行上。
    public static func writableRange(for paragraph: NSRange, in text: NSAttributedString) -> NSRange {
        let length = text.length
        guard length > 0 else { return NSRange(location: 0, length: 0) }
        let start = min(max(paragraph.location, 0), length)
        let end = min(max(paragraph.location + paragraph.length, 0), length)
        guard end > start else {
            return NSRange(location: max(start - 1, 0), length: 1)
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
            var newFont = font
            if let existing = attributes[.font] as? UIFont {
                let traits = existing.fontDescriptor.symbolicTraits.intersection([.traitBold, .traitItalic])
                if !traits.isEmpty,
                   let descriptor = font.fontDescriptor.withSymbolicTraits(traits) {
                    newFont = UIFont(descriptor: descriptor, size: font.pointSize)
                }
            }
            text.addAttribute(.font, value: newFont, range: runRange)
        }
    }

    /// 应用 `NSParagraphStyle`：缩进、列表标记、清单悬挂缩进。
    public static func makeParagraphStyle(for style: YQParagraphStyle, theme: YQEditorTheme) -> NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        let level = CGFloat(style.indentLevel) * theme.listIndentPerLevel
        paragraph.lineSpacing = 2

        if style.listKind == .checklist {
            paragraph.firstLineHeadIndent = level
            paragraph.headIndent = level + theme.listMarkerGap
            paragraph.tabStops = [NSTextTab(textAlignment: .left, location: level + theme.listMarkerGap)]
        } else {
            paragraph.firstLineHeadIndent = level
            paragraph.headIndent = level
        }

        switch style.listKind {
        case .none, .checklist:
            break
        case .bulleted:
            paragraph.textLists = [NSTextList(markerFormat: .disc, options: 0)]
        case .dashed:
            paragraph.textLists = [NSTextList(markerFormat: .hyphen, options: 0)]
        case .numbered:
            paragraph.textLists = [NSTextList(markerFormat: .decimal, options: 0)]
        }
        return paragraph
    }

    // MARK: - 行内强调

    public static func hasEmphasis(_ emphasis: Emphasis, in text: NSAttributedString, range: NSRange) -> Bool {
        guard range.length > 0 else { return false }
        var allSet = true
        text.enumerateAttributes(in: range, options: []) { attributes, _, stop in
            if attributes[.attachment] != nil { return }
            if !contains(emphasis: emphasis, attributes: attributes) {
                allSet = false
                stop.pointee = true
            }
        }
        return allSet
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
            guard attributes[.attachment] == nil else { return }
            switch emphasis {
            case .bold, .italic:
                let font = (attributes[.font] as? UIFont) ?? UIFont.systemFont(ofSize: 17)
                let trait: UIFontDescriptor.SymbolicTraits = emphasis == .bold ? .traitBold : .traitItalic
                var traits = font.fontDescriptor.symbolicTraits
                if add { traits.insert(trait) } else { traits.remove(trait) }
                if let descriptor = font.fontDescriptor.withSymbolicTraits(traits) {
                    text.addAttribute(.font, value: UIFont(descriptor: descriptor, size: font.pointSize), range: runRange)
                }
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
                    text.addAttribute(.backgroundColor, value: theme.highlightColor, range: runRange)
                } else {
                    text.removeAttribute(.backgroundColor, range: runRange)
                }
            }
        }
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
               attributes[YQTextAttribute.checklistStrike] != nil {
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
            let trait: UIFontDescriptor.SymbolicTraits = emphasis == .bold ? .traitBold : .traitItalic
            var traits = font.fontDescriptor.symbolicTraits
            if enabled { traits.insert(trait) } else { traits.remove(trait) }
            if let descriptor = font.fontDescriptor.withSymbolicTraits(traits) {
                updated[.font] = UIFont(descriptor: descriptor, size: font.pointSize)
            }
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
            if enabled {
                updated[.backgroundColor] = theme.highlightColor
            } else {
                updated.removeValue(forKey: .backgroundColor)
            }
        }
        return updated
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
            return attributes[.backgroundColor] != nil
        }
    }
}
