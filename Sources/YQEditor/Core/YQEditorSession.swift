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
    var text: NSMutableAttributedString { storage }

    /// 当前文档的不可变快照，可安全跨边界传递或持久化。
    public var attributedText: NSAttributedString {
        NSAttributedString(attributedString: storage)
    }

    /// 当前文档的 UTF-16 长度。
    public var length: Int { storage.length }

    /// 当前文档的纯文本内容。
    public var string: String { storage.string }

    public var theme: YQEditorTheme
    public var contentSizeCategory: UIContentSizeCategory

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

    public func style(at index: Int) -> YQParagraphStyle {
        YQParagraphEditing.style(in: text, at: index)
    }

    public func hasEmphasis(_ emphasis: YQParagraphEditing.Emphasis, in range: NSRange) -> Bool {
        YQParagraphEditing.hasEmphasis(emphasis, in: text, range: safeRange(range))
    }

    // MARK: - 文档载入

    public func setDocument(_ attributedString: NSAttributedString) {
        performStorageEdit {
            text.setAttributedString(attributedString)
            normalizeInternal()
        }
    }

    /// 用外部内容原地替换文档，不做规范化（避免打断输入与 IME）。
    public func setDocumentWithoutNormalizing(_ attributedString: NSAttributedString) {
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
            (paragraph, YQParagraphEditing.style(in: text, at: min(paragraph.location, text.length - 1)))
        }
        for (paragraph, style) in styleByParagraph.reversed() {
            let target = YQParagraphEditing.writableRange(for: paragraph, in: text)
            guard target.length > 0 else { continue }
            text.addAttribute(YQTextAttribute.paragraphStyle, value: style.encoded, range: target)
            text.addAttribute(.paragraphStyle, value: YQParagraphEditing.makeParagraphStyle(for: style, theme: theme), range: target)
            if style.listKind == .checklist {
                ensureChecklistMarker(in: paragraph, style: style)
            }
        }
        applyChecklistDecoration()
    }

    // MARK: - 段落命令

    public func setTextStyle(_ textStyle: YQParagraphStyle.TextStyle, in range: NSRange) {
        performChange(in: range) { session in
            for paragraph in YQParagraphEditing.paragraphRanges(in: session.text, intersecting: range) {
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

    /// 点击同一列表类型即取消列表；编号列表在范围内共享同一个 `NSTextList` 以保证编号连续。
    public func setList(_ listKind: YQParagraphStyle.ListKind, in range: NSRange) {
        performChange(in: range) { session in
            let paragraphs = YQParagraphEditing.paragraphRanges(in: session.text, intersecting: range)
            let isRemoving = paragraphs.first.map { session.style(at: $0.location).listKind == listKind } ?? false
            let effective: YQParagraphStyle.ListKind = isRemoving ? .none : listKind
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
                session.apply(style, to: paragraph, textList: numberedList)
                session.syncChecklistMarker(style: style, in: paragraph)
            }
        }
    }

    public func toggleEmphasis(_ emphasis: YQParagraphEditing.Emphasis, in range: NSRange) {
        performChange(in: range) { session in
            YQParagraphEditing.toggle(emphasis, in: session.text, range: session.safeRange(range), theme: session.theme)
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
            for paragraph in YQParagraphEditing.paragraphRanges(in: session.text, intersecting: range) {
                var style = session.style(at: paragraph.location)
                let target = min(max(style.indentLevel + delta, 0), YQParagraphStyle.maxIndentLevel)
                guard target != style.indentLevel else { continue }
                style.indentLevel = target
                session.apply(style, to: paragraph)
            }
        }
    }

    public func toggleChecklist(in range: NSRange) {
        performChange(in: range) { session in
            for paragraph in YQParagraphEditing.paragraphRanges(in: session.text, intersecting: range) {
                var style = session.style(at: paragraph.location)
                guard style.listKind == .checklist else { continue }
                style.checklistState = (style.checklistState ?? .unchecked) == .checked ? .unchecked : .checked
                session.apply(style, to: paragraph)
                session.syncChecklistMarker(style: style, in: paragraph)
            }
        }
    }

    // MARK: - 换行与列表延续

    /// 处理 Return：
    /// - 空列表项（无选区）：不额外插入换行；有缩进时先减少一级缩进，0 级缩进时原地退出列表并清除标记。
    /// - 非空列表项：延续当前列表并复用前段 `NSTextList`（保证编号连续）；核对清单新项为未勾选。
    /// - 非列表的标题/小标题/副标题在行尾按回车：新段落自动回落为 `.body` 正文样式。
    public func insertNewline(at range: NSRange) -> Int {
        performStorageEdit {
            let safe = safeRange(range)
            let paragraph = YQParagraphEditing.paragraphRange(in: text, at: safe.location)
            let current = style(at: paragraph.location)
            let content = paragraphContent(in: paragraph)
            let lengthBefore = text.length
            let scope = affectedScope(for: safe)
            let beforeText = text.attributedSubstring(from: scope)

            // 1. 空列表项按回车（无选区）：优先退缩进，0 级时原地退出列表，不额外换行。
            if current.listKind != .none,
               safe.length == 0,
               content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                var updated = current
                if updated.indentLevel > 0 {
                    updated.indentLevel -= 1
                    apply(updated, to: paragraph)
                    let markerLength = YQParagraphEditing.checklistMarkerLength(in: text, paragraph: paragraph)
                    recordEdit(scope: scope, beforeText: beforeText, lengthBefore: lengthBefore)
                    return min(paragraph.location + markerLength, text.length)
                } else {
                    updated.listKind = .none
                    updated.checklistState = nil
                    removeChecklistMarker(in: safeRange(paragraph))
                    let updatedParagraph = YQParagraphEditing.paragraphRange(in: text, at: min(paragraph.location, text.length))
                    apply(updated, to: updatedParagraph)
                    let updatedScope = NSRange(
                        location: scope.location,
                        length: max(scope.length + text.length - lengthBefore, 0)
                    )
                    applyChecklistDecoration(in: updatedScope)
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
                   (text.string as NSString).character(at: paragraphEnd - 1) == 0x0A {
                    return safe.location == paragraphEnd - 1
                }
                return safe.location == paragraphEnd
            }()

            // 提前取前段共享的 NSTextList，确保编号列表回车后连续递增（1. 2. 3.）。
            let sharedTextList = existingTextList(at: paragraph.location, for: current.listKind)

            text.replaceCharacters(in: safe, with: "\n")
            let caret = safe.location + 1
            let newParagraph = YQParagraphEditing.paragraphRange(in: text, at: caret)

            var result = min(caret, text.length)
            if current.listKind != .none {
                var continuation = current
                continuation.checklistState = current.listKind == .checklist ? .unchecked : nil
                apply(continuation, to: newParagraph, textList: sharedTextList)
                if continuation.listKind == .checklist {
                    let inserted = ensureChecklistMarker(in: newParagraph, style: continuation)
                    result = min(caret + inserted, text.length)
                }
                let updatedScope = NSRange(
                    location: scope.location,
                    length: max(scope.length + text.length - lengthBefore, 0)
                )
                applyChecklistDecoration(in: updatedScope)
            } else if isAtParagraphEnd,
                      current.textStyle == .title || current.textStyle == .heading || current.textStyle == .subheading {
                // 标题/小标题/副标题在行尾按回车：新段落自动回落正文样式。
                var bodyStyle = current
                bodyStyle.textStyle = .body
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
            recordEdit(scope: scope, beforeText: beforeText, lengthBefore: lengthBefore)
            return result
        }
    }

    /// 清单行首按退格时调用：原地移除圆点与制表符、退出清单并清理勾选装饰，保留正文文字。
    @discardableResult
    public func exitChecklist(in range: NSRange) -> Int {
        performStorageEdit {
            let safe = safeRange(range)
            let paragraph = YQParagraphEditing.paragraphRange(in: text, at: safe.location)
            var current = style(at: paragraph.location)
            guard current.listKind == .checklist else { return safe.location }

            let scope = affectedScope(for: paragraph)
            let beforeText = text.attributedSubstring(from: scope)
            let lengthBefore = text.length

            removeChecklistMarker(in: safeRange(paragraph))
            current.listKind = .none
            current.checklistState = nil
            let updatedParagraph = YQParagraphEditing.paragraphRange(in: text, at: min(paragraph.location, text.length))
            apply(current, to: updatedParagraph)

            let updatedScope = NSRange(
                location: scope.location,
                length: max(scope.length + text.length - lengthBefore, 0)
            )
            applyChecklistDecoration(in: updatedScope)
            recordEdit(scope: scope, beforeText: beforeText, lengthBefore: lengthBefore)
            return min(paragraph.location, text.length)
        }
    }

    /// 跨段删除/粘贴后的轻量清单结构自愈：只扫描受影响段落，补齐缺失圆点或剥离孤立圆点。
    @discardableResult
    func repairChecklistIntegrity(in range: NSRange) -> Bool {
        performStorageEdit {
            guard text.length > 0 else { return false }
            let paragraphs = YQParagraphEditing.paragraphRanges(in: text, intersecting: safeRange(range))
            var repaired = false
            for paragraph in paragraphs.reversed() {
                guard paragraph.location < text.length else { continue }
                let current = style(at: paragraph.location)
                let markerLength = YQParagraphEditing.checklistMarkerLength(in: text, paragraph: paragraph)
                if current.listKind == .checklist, markerLength == 0 {
                    ensureChecklistMarker(in: paragraph, style: current)
                    repaired = true
                } else if current.listKind != .checklist, markerLength > 0 {
                    removeChecklistMarker(in: safeRange(paragraph))
                    repaired = true
                }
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
        performStorageEdit {
            text.replaceCharacters(in: safeRange(range), with: attributedString)
        }
    }

    // MARK: - 内部

    /// 命令的改动必须落在由 `scope` 推导出的段落并集内，否则撤销会漏内容；
    /// 新增跨段落的批量命令时，按改动并集传 `scope`。
    private func performChange(in scope: NSRange, _ body: (YQEditorSession) -> Void) {
        performStorageEdit {
            let affected = affectedScope(for: scope)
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
           text.attributedSubstring(from: after).isEqual(to: beforeText) {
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
    private func affectedScope(for range: NSRange) -> NSRange {
        let safe = safeRange(range)
        let paragraphs = YQParagraphEditing.paragraphRanges(in: text, intersecting: safe)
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

    private func existingTextList(at location: Int, for listKind: YQParagraphStyle.ListKind) -> NSTextList? {
        guard text.length > 0 else { return nil }
        let expectedFormat: NSTextList.MarkerFormat
        switch listKind {
        case .numbered: expectedFormat = .decimal
        case .bulleted: expectedFormat = .disc
        case .dashed: expectedFormat = .hyphen
        case .none, .checklist: return nil
        }
        let probe = min(max(location, 0), text.length - 1)
        guard let existing = text.attribute(.paragraphStyle, at: probe, effectiveRange: nil) as? NSParagraphStyle,
              let list = existing.textLists.first,
              list.markerFormat == expectedFormat else {
            return nil
        }
        return list
    }

    private func apply(_ style: YQParagraphStyle, to paragraph: NSRange, textList: NSTextList? = nil) {
        let target = YQParagraphEditing.writableRange(for: safeRange(paragraph), in: text)
        guard target.length > 0 else { return }
        text.addAttribute(YQTextAttribute.paragraphStyle, value: style.encoded, range: target)
        let paragraphStyle = YQParagraphEditing.makeParagraphStyle(for: style, theme: theme)
        if let textList {
            let mutable = paragraphStyle.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
            mutable.textLists = [textList]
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
    private func ensureChecklistMarker(in paragraph: NSRange, style: YQParagraphStyle) -> Int {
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
                YQTextAttribute.paragraphStyle: style.encoded,
                .paragraphStyle: YQParagraphEditing.makeParagraphStyle(for: style, theme: theme)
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

    private func syncChecklistMarker(style: YQParagraphStyle, in paragraph: NSRange) {
        if style.listKind == .checklist {
            ensureChecklistMarker(in: paragraph, style: style)
        } else {
            removeChecklistMarker(in: safeRange(paragraph))
        }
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
            if attributes[.attachment] == nil, runRange.length > 0 {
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

    /// 换肤后重建清单圆点：圆点颜色烘在图片里，只能整体重建。
    func rebuildChecklistMarkers() {
        performStorageEdit {
            guard text.length > 0 else { return }
            for paragraph in YQParagraphEditing.paragraphRanges(in: text).reversed() {
                let style = YQParagraphEditing.style(in: text, at: min(paragraph.location, text.length - 1))
                guard style.listKind == .checklist else { continue }
                removeChecklistMarker(in: safeRange(YQParagraphEditing.paragraphRange(in: text, at: paragraph.location)))
            }
        }
    }
}
