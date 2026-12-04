import UIKit

/// 编辑内核：持有文档、执行全部格式命令并记录局部撤销信息。不依赖 UI，可直接单测。
/// 格式命令全部在主线程执行。
@MainActor
public final class TextEditingSession: NSObject {
    public private(set) var text: NSMutableAttributedString
    public var theme: EditorTheme
    public var contentSizeCategory: UIContentSizeCategory

    /// 一次命令的局部改动：只持有受影响段落的「改动前」内容，撤销与文档总大小无关。
    struct TextEdit {
        let before: NSRange
        let beforeText: NSAttributedString
        let after: NSRange
    }

    /// 最近一次命令的改动范围，供调用方组装撤销记录。
    private(set) var lastEdit: TextEdit?

    public init(
        text: NSAttributedString = NSAttributedString(),
        theme: EditorTheme = .notes,
        contentSizeCategory: UIContentSizeCategory = .large
    ) {
        self.text = NSMutableAttributedString(attributedString: text)
        self.theme = theme
        self.contentSizeCategory = contentSizeCategory
        super.init()
    }

    // MARK: - 读取

    public func style(at index: Int) -> ParagraphStyle {
        ParagraphEditing.style(in: text, at: index)
    }

    public func hasEmphasis(_ emphasis: ParagraphEditing.Emphasis, in range: NSRange) -> Bool {
        ParagraphEditing.hasEmphasis(emphasis, in: text, range: safeRange(range))
    }

    // MARK: - 文档载入

    public func setDocument(_ attributedString: NSAttributedString) {
        text = NSMutableAttributedString(attributedString: attributedString)
        normalize()
    }

    /// 用用户输入后的内容替换文档，不做规范化（避免打断输入与 IME）。
    public func setDocumentWithoutNormalizing(_ attributedString: NSAttributedString) {
        text = NSMutableAttributedString(attributedString: attributedString)
    }

    /// 补齐段落属性、重建清单圆点；从右向左处理以保持段落范围有效。
    public func normalize() {
        guard text.length > 0 else { return }
        let styleByParagraph = ParagraphEditing.paragraphRanges(in: text).map { paragraph in
            (paragraph, ParagraphEditing.style(in: text, at: min(paragraph.location, text.length - 1)))
        }
        for (paragraph, style) in styleByParagraph.reversed() {
            let target = ParagraphEditing.writableRange(for: paragraph, in: text)
            guard target.length > 0 else { continue }
            text.addAttribute(RichTextAttribute.paragraphStyle, value: style.encoded, range: target)
            text.addAttribute(.paragraphStyle, value: ParagraphEditing.makeParagraphStyle(for: style, theme: theme), range: target)
            if style.listKind == .checklist {
                ensureChecklistMarker(in: paragraph, style: style)
            }
        }
        applyChecklistDecoration()
    }

    // MARK: - 段落命令

    public func setTextStyle(_ textStyle: ParagraphStyle.TextStyle, in range: NSRange) {
        performChange(in: range) { session in
            for paragraph in ParagraphEditing.paragraphRanges(in: session.text, intersecting: range) {
                var style = session.style(at: paragraph.location)
                style.textStyle = textStyle
                session.apply(style, to: paragraph)
                ParagraphEditing.applyFont(
                    textStyle,
                    to: session.text,
                    range: session.safeRange(paragraph),
                    theme: session.theme,
                    contentSizeCategory: session.contentSizeCategory
                )
            }
        }
    }

    /// 点击同一列表类型即取消列表；编号列表在范围内共享同一个 `NSTextList` 以保证编号连续。
    public func setList(_ listKind: ParagraphStyle.ListKind, in range: NSRange) {
        performChange(in: range) { session in
            let paragraphs = ParagraphEditing.paragraphRanges(in: session.text, intersecting: range)
            let isRemoving = paragraphs.first.map { session.style(at: $0.location).listKind == listKind } ?? false
            let effective: ParagraphStyle.ListKind = isRemoving ? .none : listKind
            let numberedList: NSTextList? = {
                guard effective == .numbered else { return nil }
                if let first = paragraphs.first,
                   let existing = session.text.attribute(
                       .paragraphStyle, at: min(first.location, max(session.text.length - 1, 0)), effectiveRange: nil
                   ) as? NSParagraphStyle,
                   let list = existing.textLists.first,
                   list.markerFormat == .decimal {
                    return list
                }
                return NSTextList(markerFormat: .decimal, options: 0)
            }()

            for paragraph in paragraphs.reversed() {
                var style = session.style(at: paragraph.location)
                style.listKind = effective
                style.checklistState = effective == .checklist ? (style.checklistState ?? .unchecked) : nil
                session.apply(style, to: paragraph, numberedList: numberedList)
                session.syncChecklistMarker(style: style, in: paragraph)
            }
        }
    }

    public func toggleEmphasis(_ emphasis: ParagraphEditing.Emphasis, in range: NSRange) {
        performChange(in: range) { session in
            ParagraphEditing.toggle(emphasis, in: session.text, range: session.safeRange(range), theme: session.theme)
        }
    }

    /// 文字颜色直接写 `.foregroundColor`：RTFD 往返天然保留，无需额外标记属性。
    public func setTextColor(_ color: UIColor?, in range: NSRange) {
        performChange(in: range) { session in
            let target = session.safeRange(range)
            guard target.length > 0 else { return }
            session.text.addAttribute(.foregroundColor, value: color ?? session.theme.textColor, range: target)
        }
    }

    public func indent(delta: Int, in range: NSRange) {
        performChange(in: range) { session in
            for paragraph in ParagraphEditing.paragraphRanges(in: session.text, intersecting: range) {
                var style = session.style(at: paragraph.location)
                let target = min(max(style.indentLevel + delta, 0), ParagraphStyle.maxIndentLevel)
                guard target != style.indentLevel else { continue }
                style.indentLevel = target
                session.apply(style, to: paragraph)
            }
        }
    }

    public func toggleChecklist(in range: NSRange) {
        performChange(in: range) { session in
            for paragraph in ParagraphEditing.paragraphRanges(in: session.text, intersecting: range) {
                var style = session.style(at: paragraph.location)
                guard style.listKind == .checklist else { continue }
                style.checklistState = (style.checklistState ?? .unchecked) == .checked ? .unchecked : .checked
                session.apply(style, to: paragraph)
                session.syncChecklistMarker(style: style, in: paragraph)
            }
        }
    }

    // MARK: - 换行与列表延续

    /// 处理 Return：非空列表项延续列表，空项退出列表。返回插入后的光标位置。
    public func insertNewline(at range: NSRange) -> Int {
        let paragraph = ParagraphEditing.paragraphRange(in: text, at: range.location)
        let current = style(at: paragraph.location)
        let content = paragraphContent(in: paragraph)
        let lengthBefore = text.length
        let scope = NSRange(location: paragraph.location, length: paragraph.length)
        let beforeText = text.attributedSubstring(from: scope)

        text.replaceCharacters(in: safeRange(range), with: "\n")
        let caret = range.location + 1
        let newParagraph = ParagraphEditing.paragraphRange(in: text, at: caret)

        var result = min(caret, text.length)
        if current.listKind != .none {
            if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                var ended = current
                ended.listKind = .none
                ended.checklistState = nil
                apply(ended, to: newParagraph)
            } else {
                var continuation = current
                continuation.checklistState = current.listKind == .checklist ? .unchecked : nil
                apply(continuation, to: newParagraph)
                if continuation.listKind == .checklist {
                    let inserted = ensureChecklistMarker(in: newParagraph, style: continuation)
                    result = min(caret + inserted, text.length)
                }
            }
            applyChecklistDecoration()
        }
        recordEdit(scope: scope, beforeText: beforeText, lengthBefore: lengthBefore)
        return result
    }

    // MARK: - 图片

    /// 在选区插入图片（独占一段）。返回插入后的光标位置。
    @discardableResult
    public func insertImage(_ image: UIImage, at range: NSRange, maxWidth: CGFloat) -> Int {
        let pixelSize = CGSize(
            width: max(image.size.width * image.scale, 1),
            height: max(image.size.height * image.scale, 1)
        )
        // 没有原始文件数据时才编码一次；Demo 的相册路径走下方 `insertImage(data:)`。
        guard let originalData = image.pngData() ?? image.jpegData(compressionQuality: 0.95) else {
            return range.location
        }
        return insertImage(
            originalData: originalData,
            pixelSize: pixelSize,
            at: range,
            maxWidth: maxWidth
        )
    }

    /// 用相册得到的原始压缩数据插入图片，避免再次编码原图。
    @discardableResult
    public func insertImage(
        originalData: Data,
        at range: NSRange,
        maxWidth: CGFloat
    ) -> Int {
        guard let geometry = ImageMetadata.geometry(of: originalData) else { return range.location }
        return insertImage(
            originalData: originalData,
            pixelSize: geometry.pixelSize,
            at: range,
            maxWidth: maxWidth
        )
    }

    /// 图片插入的共用路径：只解码缩略图，原图压缩数据原样保留。
    @discardableResult
    private func insertImage(
        originalData: Data,
        pixelSize: CGSize,
        at range: NSRange,
        maxWidth: CGFloat
    ) -> Int {
        let scale = ImageDownsampler.fallbackScale
        let targetWidth = maxWidth > 0 ? maxWidth : pixelSize.width
        let thumbnailBudget = min(targetWidth * scale, theme.maxImageThumbnailPixelDimension)
        guard let thumbnail = ImageDownsampler.thumbnail(
            from: originalData,
            maxPixelDimension: max(thumbnailBudget, 1),
            scale: 1
        ) else { return range.location }

        let attachment = ImageAttachment(
            thumbnail: thumbnail,
            originalData: originalData,
            pixelSize: pixelSize,
            thumbnailMaxPixelDimension: theme.maxImageThumbnailPixelDimension
        )
        // 视图未完成布局时 maxWidth 可能为 0 或负；此时保留图片自身尺寸作为中性初值，
        // 首次布局会按编辑区实际宽度重新铺满。
        if maxWidth > 0 {
            attachment.updateDisplayWidth(maxWidth)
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

        let imageParagraph = ParagraphEditing.paragraphRange(in: text, at: safe.location + leadingLength)
        var style = ParagraphStyle(textStyle: style(at: imageParagraph.location).textStyle)
        style.listKind = .none
        apply(style, to: imageParagraph)

        let caret = safe.location + payload.length
        recordEdit(scope: scope, beforeText: beforeText, lengthBefore: lengthBefore)
        return min(caret, text.length)
    }

    /// 撤销/重做专用：把一段内容换回此前记录的样子（内容已是规范化结果，不再 normalize）。
    public func replace(_ range: NSRange, with attributedString: NSAttributedString) {
        text.replaceCharacters(in: safeRange(range), with: attributedString)
    }

    // MARK: - 内部

    /// 命令的改动必须落在由 `scope` 推导出的段落并集内，否则撤销会漏内容；
    /// 新增跨段落的批量命令时，按改动并集传 `scope`。
    private func performChange(in scope: NSRange, _ body: (TextEditingSession) -> Void) {
        let affected = affectedScope(for: scope)
        let beforeText = text.attributedSubstring(from: affected)
        let lengthBefore = text.length
        body(self)
        // 段落样式可能刚变过（如退出清单），只在本范围内重算勾选装饰。
        applyChecklistDecoration(in: NSRange(location: affected.location, length: max(affected.length + text.length - lengthBefore, 0)))
        recordEdit(scope: affected, beforeText: beforeText, lengthBefore: lengthBefore)
    }

    private func recordEdit(scope: NSRange, beforeText: NSAttributedString, lengthBefore: Int) {
        let delta = text.length - lengthBefore
        lastEdit = TextEdit(
            before: scope,
            beforeText: beforeText,
            after: NSRange(location: scope.location, length: max(scope.length + delta, 0))
        )
    }

    /// 命令作用范围 → 它覆盖到的段落并集。
    private func affectedScope(for range: NSRange) -> NSRange {
        let safe = safeRange(range)
        let paragraphs = ParagraphEditing.paragraphRanges(in: text, intersecting: safe)
        guard let first = paragraphs.first, let last = paragraphs.last else { return safe }
        let start = min(first.location, safe.location)
        let end = max(last.location + last.length, safe.location + safe.length)
        return NSRange(location: start, length: max(min(end, text.length) - start, 0))
    }

    func safeRange(_ range: NSRange) -> NSRange {
        let location = min(max(range.location, 0), text.length)
        let length = min(max(range.length, 0), text.length - location)
        return NSRange(location: location, length: length)
    }

    private func apply(_ style: ParagraphStyle, to paragraph: NSRange, numberedList: NSTextList? = nil) {
        let target = ParagraphEditing.writableRange(for: safeRange(paragraph), in: text)
        guard target.length > 0 else { return }
        text.addAttribute(RichTextAttribute.paragraphStyle, value: style.encoded, range: target)
        let paragraphStyle = ParagraphEditing.makeParagraphStyle(for: style, theme: theme)
        if let numberedList {
            let mutable = paragraphStyle.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
            mutable.textLists = [numberedList]
            text.addAttribute(.paragraphStyle, value: mutable, range: target)
        } else {
            text.addAttribute(.paragraphStyle, value: paragraphStyle, range: target)
        }
    }

    private func paragraphContent(in paragraph: NSRange) -> String {
        text.attributedSubstring(from: safeRange(paragraph)).string
            .replacingOccurrences(of: "\t", with: "")
            .replacingOccurrences(of: "\u{FFFC}", with: "")
    }

    /// 保证清单段落行首有圆点与制表符，返回标记占用的长度；已存在同状态标记时返回 0。
    @discardableResult
    private func ensureChecklistMarker(in paragraph: NSRange, style: ParagraphStyle) -> Int {
        let target = safeRange(paragraph)
        let state = style.checklistState ?? .unchecked
        if target.length > 0, let attachment = text.attribute(.attachment, at: target.location, effectiveRange: nil) {
            if let existing = attachment as? ChecklistAttachment, existing.state == state { return 0 }
            // RTFD 往返后清单圆点会退化成普通图片附件，这里统一换成自绘圆点。
            removeChecklistMarker(in: target)
        }
        guard target.location <= text.length else { return 0 }
        let marker = NSMutableAttributedString(attachment: ChecklistAttachment(state: state, theme: theme))
        marker.append(NSAttributedString(string: "\t"))
        marker.addAttributes(
            [
                RichTextAttribute.paragraphStyle: style.encoded,
                .paragraphStyle: ParagraphEditing.makeParagraphStyle(for: style, theme: theme)
            ],
            range: NSRange(location: 0, length: marker.length)
        )
        text.insert(marker, at: target.location)
        return marker.length
    }

    /// 只删除清单圆点（自绘或 RTFD 往返后退化的小图附件），不动行首图片。
    private func removeChecklistMarker(in range: NSRange) {
        guard range.length > 0 else { return }
        guard let attachment = text.attribute(.attachment, at: range.location, effectiveRange: nil) as? NSTextAttachment
        else { return }
        if !(attachment is ChecklistAttachment), attachment.bounds.width > 24 || attachment.bounds.height > 24 {
            return
        }
        var length = 1
        if range.length > 1, (text.string as NSString).character(at: range.location + 1) == 0x09 {
            length = 2
        }
        text.deleteCharacters(in: NSRange(location: range.location, length: min(length, range.length)))
    }

    private func syncChecklistMarker(style: ParagraphStyle, in paragraph: NSRange) {
        if style.listKind == .checklist {
            ensureChecklistMarker(in: paragraph, style: style)
        } else {
            removeChecklistMarker(in: safeRange(paragraph))
        }
    }

    /// 已勾选的清单段落追加删除线与次要色；只重算落在 `range` 内的段落。
    private func applyChecklistDecoration(in range: NSRange) {
        for paragraph in ParagraphEditing.paragraphRanges(in: text, intersecting: range) {
            applyChecklistDecoration(inParagraph: paragraph)
        }
    }

    private func applyChecklistDecoration() {
        for paragraph in ParagraphEditing.paragraphRanges(in: text) {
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
        let style = ParagraphEditing.style(in: text, at: target.location)
        let checked = style.listKind == .checklist && (style.checklistState ?? .unchecked) == .checked
        var offset = target.location
        while offset < target.location + target.length {
            var run = NSRange(location: offset, length: 0)
            let attributes = text.attributes(at: offset, effectiveRange: &run)
            let runRange = NSIntersectionRange(run, target)
            if attributes[.attachment] == nil, runRange.length > 0 {
                let decorated = attributes[RichTextAttribute.checklistStrike] != nil
                let struck = ((attributes[.strikethroughStyle] as? Int) ?? 0) != 0
                if checked {
                    // 已有手写删除线时只染色、不打标记，取消勾选才不会误删它。
                    if !struck || decorated {
                        text.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: runRange)
                        text.addAttribute(RichTextAttribute.checklistStrike, value: true, range: runRange)
                    }
                    if isThemedColor(attributes[.foregroundColor] as? UIColor) {
                        text.addAttribute(.foregroundColor, value: theme.secondaryTextColor, range: runRange)
                    }
                } else {
                    if decorated {
                        text.removeAttribute(.strikethroughStyle, range: runRange)
                        text.removeAttribute(RichTextAttribute.checklistStrike, range: runRange)
                    }
                    if isThemedColor(attributes[.foregroundColor] as? UIColor) {
                        text.addAttribute(.foregroundColor, value: theme.textColor, range: runRange)
                    }
                }
            }
            offset = max(runRange.location + runRange.length, offset + 1)
        }
    }

    /// 换肤后重建清单圆点：圆点颜色烘在图片里，只能整体重建。
    func rebuildChecklistMarkers() {
        guard text.length > 0 else { return }
        for paragraph in ParagraphEditing.paragraphRanges(in: text).reversed() {
            let style = ParagraphEditing.style(in: text, at: min(paragraph.location, text.length - 1))
            guard style.listKind == .checklist else { continue }
            removeChecklistMarker(in: safeRange(ParagraphEditing.paragraphRange(in: text, at: paragraph.location)))
        }
    }
}
