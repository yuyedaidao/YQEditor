import UIKit

/// 编辑内核：持有文档、执行全部格式命令并注册撤销。不依赖 UI，可直接单测。
/// 格式命令全部在主线程执行（与 UndoManager 同一隔离域）。
@MainActor
public final class TextEditingSession: NSObject {
    public private(set) var text: NSMutableAttributedString
    public var theme: EditorTheme
    public var contentSizeCategory: UIContentSizeCategory
    public var undoManager: UndoManager?

    public init(
        text: NSAttributedString = NSAttributedString(),
        theme: EditorTheme = .notes,
        contentSizeCategory: UIContentSizeCategory = .large,
        undoManager: UndoManager? = nil
    ) {
        self.text = NSMutableAttributedString(attributedString: text)
        self.theme = theme
        self.contentSizeCategory = contentSizeCategory
        self.undoManager = undoManager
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
        performChange { session in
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
        performChange { session in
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
            session.applyChecklistDecoration()
        }
    }

    public func toggleEmphasis(_ emphasis: ParagraphEditing.Emphasis, in range: NSRange) {
        performChange { session in
            ParagraphEditing.toggle(emphasis, in: session.text, range: session.safeRange(range), theme: session.theme)
        }
    }

    public func indent(delta: Int, in range: NSRange) {
        performChange { session in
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
        performChange { session in
            for paragraph in ParagraphEditing.paragraphRanges(in: session.text, intersecting: range) {
                var style = session.style(at: paragraph.location)
                guard style.listKind == .checklist else { continue }
                style.checklistState = (style.checklistState ?? .unchecked) == .checked ? .unchecked : .checked
                session.apply(style, to: paragraph)
                session.syncChecklistMarker(style: style, in: paragraph)
            }
            session.applyChecklistDecoration()
        }
    }

    // MARK: - 换行与列表延续

    /// 处理 Return：非空列表项延续列表，空项退出列表。返回插入后的光标位置。
    public func insertNewline(at range: NSRange) -> Int {
        let paragraph = ParagraphEditing.paragraphRange(in: text, at: range.location)
        let current = style(at: paragraph.location)
        let content = paragraphContent(in: paragraph)
        let snapshot = text.copy() as? NSAttributedString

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
        registerUndo(snapshot: snapshot)
        return result
    }

    // MARK: - 图片

    /// 在选区插入图片（独占一段）。返回插入后的光标位置。
    @discardableResult
    public func insertImage(_ image: UIImage, at range: NSRange, maxWidth: CGFloat) -> Int {
        let downsampled = ImageDownsampler.downsampledImage(image, maxPixelDimension: theme.maxImagePixelDimension)
        guard let pngData = downsampled.pngData() else { return range.location }
        let ratio = downsampled.size.height / max(downsampled.size.width, 1)
        let width = min(maxWidth * theme.defaultImageWidthRatio, downsampled.size.width)
        let attachment = ImageAttachment(image: downsampled, displayWidth: width, pngData: pngData)
        attachment.bounds = CGRect(x: 0, y: 0, width: width, height: width * ratio)

        let snapshot = text.copy() as? NSAttributedString
        let safe = safeRange(range)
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
        registerUndo(snapshot: snapshot)
        return min(caret, text.length)
    }

    // MARK: - 内部

    private func performChange(_ body: (TextEditingSession) -> Void) {
        let snapshot = text.copy() as? NSAttributedString
        body(self)
        registerUndo(snapshot: snapshot)
    }

    private func registerUndo(snapshot: NSAttributedString?) {
        guard let snapshot, let undoManager else { return }
        undoManager.registerUndo(withTarget: self, selector: #selector(restore(_:)), object: snapshot)
    }

    /// 撤销/重做共用：恢复快照，并把当前内容注册为反向操作。
    @objc private func restore(_ snapshot: NSAttributedString) {
        let current = text.copy() as? NSAttributedString
        setDocument(snapshot)
        if let current, let undoManager {
            undoManager.registerUndo(withTarget: self, selector: #selector(restore(_:)), object: current)
        }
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

    /// 已勾选的清单段落追加删除线与次要色。
    private func applyChecklistDecoration() {
        for paragraph in ParagraphEditing.paragraphRanges(in: text) {
            let target = safeRange(paragraph)
            guard target.length > 0 else { continue }
            let style = ParagraphEditing.style(in: text, at: target.location)
            guard style.listKind == .checklist else { continue }
            let checked = (style.checklistState ?? .unchecked) == .checked
            var offset = target.location
            while offset < target.location + target.length {
                var run = NSRange(location: offset, length: 0)
                let attributes = text.attributes(at: offset, effectiveRange: &run)
                let runRange = NSIntersectionRange(run, target)
                if attributes[.attachment] == nil, runRange.length > 0 {
                    if checked {
                        text.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: runRange)
                        text.addAttribute(.foregroundColor, value: theme.secondaryTextColor, range: runRange)
                    } else {
                        text.removeAttribute(.strikethroughStyle, range: runRange)
                        text.addAttribute(.foregroundColor, value: theme.textColor, range: runRange)
                    }
                }
                offset = max(runRange.location + runRange.length, offset + 1)
            }
        }
    }
}
