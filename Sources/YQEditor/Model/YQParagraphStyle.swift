import UIKit

/// 段落样式与属性键：SDK 对外暴露的全部格式语义。
public enum YQTextAttribute {
    /// 段落样式属性键，值为 `YQParagraphStyle.encoded`（字符串，保证 RTFD 往返安全）。
    public static let paragraphStyle = NSAttributedString.Key("com.yq.notes.paragraphStyle")
    /// 标记「这条删除线是勾选装饰加的」：取消勾选时只删带标记的删除线，不碰用户手写的。
    static let checklistStrike = NSAttributedString.Key("com.yq.notes.checklistStrike")
    /// 标记「这段前缀是 SDK 自动生成的列表符号（如 `•\t` / `–\t` / `1.\t`）」：
    /// 导出 RTFD 时剥离、行内强调跳过、光标禁止落入前缀内部。
    static let listMarker = NSAttributedString.Key("com.yq.notes.listMarker")
}

/// 段落样式：文本样式与列表类型正交（列表内可保留文本样式）。
public struct YQParagraphStyle: Hashable, Sendable {
    public enum TextStyle: String, CaseIterable, Sendable {
        // 声明顺序 = 格式面板样式条的排列顺序，与系统备忘录一致（小标题在副标题前）。
        case title, heading, subheading, body, monospaced
    }

    public enum ListKind: String, CaseIterable, Sendable {
        case none, bulleted, dashed, numbered, checklist
    }

    public enum ChecklistState: String, Sendable {
        case unchecked, checked
    }

    public static let maxIndentLevel = 5

    public var textStyle: TextStyle
    public var listKind: ListKind
    public var indentLevel: Int
    public var checklistState: ChecklistState?

    public init(
        textStyle: TextStyle = .body,
        listKind: ListKind = .none,
        indentLevel: Int = 0,
        checklistState: ChecklistState? = nil
    ) {
        self.textStyle = textStyle
        self.listKind = listKind
        self.indentLevel = min(max(indentLevel, 0), Self.maxIndentLevel)
        self.checklistState = listKind == .checklist ? (checklistState ?? .unchecked) : nil
    }

    public static let body = YQParagraphStyle()

    /// 编码为稳定字符串：`textStyle|listKind|indentLevel|checklistState`。
    public var encoded: String {
        "\(textStyle.rawValue)|\(listKind.rawValue)|\(indentLevel)|\(checklistState?.rawValue ?? "-")"
    }

    /// 宽容解码：无法识别的取值逐项回落到默认值，绝不抛错。
    public init(encoded: String) {
        let parts = encoded.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        let textStyle = parts.count > 0 ? (TextStyle(rawValue: parts[0]) ?? .body) : .body
        let listKind = parts.count > 1 ? (ListKind(rawValue: parts[1]) ?? .none) : .none
        let indent = parts.count > 2 ? (Int(parts[2]) ?? 0) : 0
        let checklist = parts.count > 3 ? ChecklistState(rawValue: parts[3]) : nil
        self.init(textStyle: textStyle, listKind: listKind, indentLevel: indent, checklistState: checklist)
    }
}

/// 文档级能力：内容导出与载入。
///
/// 容器是「RTFD 字节 + 段落样式表」的二进制 plist：RTFD 只保留系统认识的行内属性，
/// 自定义段落属性必须旁路保存，否则往返后样式全丢。
public enum YQEditorDocument {
    private static let rtfdKey = "rtfd"
    private static let stylesKey = "paragraphStyles"
    private static let highlightsKey = "highlights"
    private static let versionKey = "version"
    private static let currentVersion = 1

    /// 将导出副本中的 `ImageAttachment` 物化为携带原始压缩字节的 `NSTextAttachment`。
    /// 运行期的 `ImageAttachment` 不常驻 `FileWrapper`，因此仅在导出这一刻按需构造。
    private static func materializeImageAttachmentsForExport(in mutable: NSMutableAttributedString) throws {
        let full = NSRange(location: 0, length: mutable.length)
        var replacements: [(NSRange, NSTextAttachment)] = []
        var exportError: Error?

        mutable.enumerateAttribute(.attachment, in: full, options: []) { value, range, stop in
            guard let attachment = value as? ImageAttachment else { return }
            do {
                let wrapper = try attachment.makeExportFileWrapper()
                let exported = NSTextAttachment(data: nil, ofType: attachment.content.contentType)
                exported.fileWrapper = wrapper
                exported.bounds = attachment.bounds
                replacements.append((range, exported))
            } catch {
                EditorLogger.document.error("导出图片附件失败（id=\(attachment.content.id.uuidString, privacy: .public)）：\(error.localizedDescription, privacy: .public)")
                exportError = error
                stop.pointee = true
            }
        }

        if let exportError {
            throw exportError
        }
        for (range, attachment) in replacements {
            mutable.addAttribute(.attachment, value: attachment, range: range)
        }
    }

    /// RTFD 读回来的附件是系统 `NSTextAttachment`（`image` 为 nil，只能按文件读），
    /// 统一换成 SDK 的 `ImageAttachment`，否则重新载入后图片不显示。
    /// 这里只解析文件头元数据，不生成位图；若宿主传入 `imageSourceBuilder`，可直接落盘返回 `.file(URL)`。
    private static func restoreImageAttachments(
        in text: NSMutableAttributedString,
        thumbnailMaxPixelDimension: CGFloat,
        imageSourceBuilder: ((_ imageData: Data, _ contentType: String) throws -> YQImageDataSource)?
    ) throws {
        let full = NSRange(location: 0, length: text.length)
        var replacements: [(NSRange, ImageAttachment)] = []
        var restoreError: Error?

        text.enumerateAttribute(.attachment, in: full, options: []) { value, range, stop in
            guard
                let attachment = value as? NSTextAttachment,
                !(attachment is ImageAttachment),
                let data = attachment.fileWrapper?.regularFileContents ?? attachment.contents
            else { return }
            guard let geometry = ImageMetadata.geometry(of: data) else {
                EditorLogger.document.warning("RTFD 附件无法解析图片元数据，已跳过还原（location=\(range.location)）")
                return
            }
            do {
                let source = try imageSourceBuilder?(data, geometry.contentType) ?? .data(data)
                let content = YQImageContent(
                    source: source,
                    pixelSize: geometry.pixelSize,
                    contentType: geometry.contentType
                )
                let replacement = ImageAttachment(
                    content: content,
                    thumbnailMaxPixelDimension: thumbnailMaxPixelDimension
                )
                replacements.append((range, replacement))
            } catch {
                EditorLogger.document.error("构建还原图片数据源失败：\(error.localizedDescription, privacy: .public)")
                restoreError = error
                stop.pointee = true
            }
        }

        if let restoreError {
            throw restoreError
        }
        for (range, attachment) in replacements {
            text.addAttribute(.attachment, value: attachment, range: range)
        }
    }

    public static func data(from attributedString: NSAttributedString) throws -> Data {
        // 清单圆点与勾选装饰都是派生显示态：导出前剥离，载入时按段落样式重建。
        // 若把圆点写进 RTFD，系统会把它展开成普通图片附件，载入时再补一个，
        // 就会出现两个圆点并把正文整体后移。
        let exportable = try preparingExportableContent(attributedString)
        let range = NSRange(location: 0, length: exportable.length)
        let rtfd = try exportable.data(
            from: range,
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]
        )
        let styles = YQParagraphEditing.paragraphRanges(in: exportable).map { paragraph in
            YQParagraphEditing.style(in: exportable, at: paragraph.location).encoded
        }
        let highlights = extractHighlightRuns(in: exportable)
        var payload: [String: Any] = [
            versionKey: 1,
            rtfdKey: rtfd,
            stylesKey: styles,
        ]
        if !highlights.isEmpty {
            payload[highlightsKey] = highlights
        }
        return try PropertyListSerialization.data(fromPropertyList: payload, format: .binary, options: 0)
    }

    /// 从序列化数据还原文档。
    ///
    /// - Parameters:
    ///   - data: `YQEditorDocument.data(from:)` 生成的二进制数据。
    ///   - thumbnailMaxPixelDimension: 还原后图片缩略图的最长边像素上限。
    ///   - imageSourceBuilder: 可选回调，用于将 RTFD 解出的图片字节写入磁盘并返回 `.file(URL)`，
    ///     避免载入含多张大图的文档时原图常驻内存。未提供时默认使用 `.data(imageData)`。
    public static func attributedString(
        from data: Data,
        thumbnailMaxPixelDimension: CGFloat = YQEditorTheme.notes.maxImageThumbnailPixelDimension,
        imageSourceBuilder: ((_ imageData: Data, _ contentType: String) throws -> YQImageDataSource)? = nil
    ) throws -> NSAttributedString {
        guard
            let payload = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let rtfd = payload[rtfdKey] as? Data
        else { throw CocoaError(.fileReadCorruptFile) }

        if let version = payload[versionKey] as? Int, version > currentVersion {
            EditorLogger.document.error("不支持的文档版本：v\(version)（当前最高支持 v\(currentVersion)）")
            throw CocoaError(.fileReadCorruptFile)
        }

        let string = try NSAttributedString(
            data: rtfd,
            options: [.documentType: NSAttributedString.DocumentType.rtfd],
            documentAttributes: nil
        )
        let mutable = NSMutableAttributedString(attributedString: string)
        try restoreImageAttachments(
            in: mutable,
            thumbnailMaxPixelDimension: max(thumbnailMaxPixelDimension, 1),
            imageSourceBuilder: imageSourceBuilder
        )
        guard let styles = payload[stylesKey] as? [String] else { return mutable }

        let paragraphs = YQParagraphEditing.paragraphRanges(in: mutable)
        let alignedPairs: [(NSRange, String)]
        if styles.isEmpty {
            alignedPairs = []
        } else if styles.count == paragraphs.count {
            alignedPairs = Array(zip(paragraphs, styles))
        } else if paragraphs.count == styles.count + 1, paragraphs.last?.length == 0 {
            // Apple RTFD Reader 偶尔在末尾补出一个空段落，保守对齐前 N 段。
            EditorLogger.document.debug("RTFD 还原多出末尾空段，已保守对齐样式表")
            alignedPairs = Array(zip(paragraphs.dropLast(), styles))
        } else if styles.count == paragraphs.count + 1,
                  let last = paragraphs.last,
                  last.length > 0,
                  (mutable.string as NSString).character(at: last.location + last.length - 1) == 0x0A {
            // 反向情况：RTFD 吞掉了末尾空段但前段以换行结尾，保守对齐前 N 段。
            EditorLogger.document.debug("RTFD 还原缺少末尾空段，已保守对齐样式表")
            alignedPairs = Array(zip(paragraphs, styles.dropLast()))
        } else {
            // 真正的段落数不一致属于文件损坏，不能静默错位到邻段。
            throw CocoaError(.fileReadCorruptFile)
        }
        for (paragraph, encoded) in alignedPairs {
            let range = YQParagraphEditing.writableRange(for: paragraph, in: mutable)
            guard range.length > 0 else { continue }
            mutable.addAttribute(YQTextAttribute.paragraphStyle, value: encoded, range: range)
        }
        if let highlightRuns = payload[highlightsKey] as? [[String: Any]] {
            restoreHighlightRuns(highlightRuns, into: mutable)
        }
        return mutable
    }

    /// 提取剥离前缀后的原生荧光笔区间（旁路持久化，避免系统 RTFD 编码器丢失 iOS 18 高亮属性）。
    private static func extractHighlightRuns(in text: NSAttributedString) -> [[String: Any]] {
        guard text.length > 0 else { return [] }
        let full = NSRange(location: 0, length: text.length)
        var runs: [[String: Any]] = []
        text.enumerateAttributes(in: full, options: []) { attributes, range, _ in
            guard attributes[.attachment] == nil,
                  let color = YQParagraphEditing.highlightColor(in: attributes)
            else { return }
            runs.append([
                "location": range.location,
                "length": range.length,
                "color": color.rawValue,
            ])
        }
        return runs
    }

    private static func restoreHighlightRuns(_ runs: [[String: Any]], into mutable: NSMutableAttributedString) {
        guard mutable.length > 0 else { return }
        for item in runs {
            guard let location = item["location"] as? Int,
                  let length = item["length"] as? Int,
                  let rawColor = item["color"] as? String,
                  let color = YQHighlightColor(rawValue: rawColor),
                  location >= 0, length > 0, location < mutable.length
            else { continue }
            let clamped = NSRange(location: location, length: min(length, mutable.length - location))
            YQParagraphEditing.setHighlight(color, in: mutable, range: clamped)
        }
    }

    /// 剥掉列表派生内容（勾选装饰与全部派生列表前缀）并按需物化图片附件，返回副本；
    /// 手写删除线与正文图片不受影响。
    private static func preparingExportableContent(_ attributedString: NSAttributedString) throws -> NSAttributedString {
        let mutable = NSMutableAttributedString(attributedString: attributedString)
        stripChecklistDecoration(in: mutable)
        stripListMarkers(in: mutable)
        try materializeImageAttachmentsForExport(in: mutable)
        return mutable
    }

    /// 剥掉勾选装饰（带标记的删除线 + 标记本身），返回副本；手写删除线不受影响。
    private static func stripChecklistDecoration(in mutable: NSMutableAttributedString) {
        let full = NSRange(location: 0, length: mutable.length)
        var decorated: [NSRange] = []
        mutable.enumerateAttribute(YQTextAttribute.checklistStrike, in: full, options: []) { value, range, _ in
            guard value != nil else { return }
            decorated.append(range)
        }
        for range in decorated {
            mutable.removeAttribute(.strikethroughStyle, range: range)
            mutable.removeAttribute(YQTextAttribute.checklistStrike, range: range)
        }
    }

    /// 删除列表段落行首的派生前缀（清单圆点附件 + 制表符，或带 `listMarker` 标记的文本前缀）；
    /// 从后往前处理，避免段落范围失效。
    private static func stripListMarkers(in mutable: NSMutableAttributedString) {
        for paragraph in YQParagraphEditing.paragraphRanges(in: mutable).reversed() {
            guard paragraph.length > 0 else { continue }
            let markerLength = YQParagraphEditing.listMarkerLength(in: mutable, paragraph: paragraph)
            guard markerLength > 0 else { continue }
            mutable.deleteCharacters(in: NSRange(location: paragraph.location, length: markerLength))
        }
    }
}
