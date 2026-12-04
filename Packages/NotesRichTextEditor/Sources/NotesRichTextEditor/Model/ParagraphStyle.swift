import UIKit

/// 段落样式与属性键：SDK 对外暴露的全部格式语义。
public enum RichTextAttribute {
    /// 段落样式属性键，值为 `ParagraphStyle.encoded`（字符串，保证 RTFD 往返安全）。
    public static let paragraphStyle = NSAttributedString.Key("com.yq.notes.paragraphStyle")
    /// 标记「这条删除线是勾选装饰加的」：取消勾选时只删带标记的删除线，不碰用户手写的。
    static let checklistStrike = NSAttributedString.Key("com.yq.notes.checklistStrike")
}

/// 段落样式：文本样式与列表类型正交（列表内可保留文本样式）。
public struct ParagraphStyle: Hashable, Sendable {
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

    public static let body = ParagraphStyle()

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
public enum RichTextDocument {
    private static let rtfdKey = "rtfd"
    private static let stylesKey = "paragraphStyles"
    private static let versionKey = "version"

    /// RTFD 读回来的附件是系统 `NSTextAttachment`（`image` 为 nil，只能按文件读），
    /// 统一换成 SDK 的 `ImageAttachment`，否则重新载入后图片不显示也无法缩放。
    private static func restoreImageAttachments(in text: NSMutableAttributedString) {
        let full = NSRange(location: 0, length: text.length)
        var replacements: [(NSRange, ImageAttachment)] = []
        text.enumerateAttribute(.attachment, in: full, options: []) { value, range, _ in
            guard
                let attachment = value as? NSTextAttachment,
                !(attachment is ImageAttachment),
                let data = attachment.fileWrapper?.regularFileContents ?? attachment.contents,
                let image = UIImage(data: data)
            else { return }
            let width = attachment.bounds.width > 0 ? attachment.bounds.width : image.size.width
            let replacement = ImageAttachment(image: image, displayWidth: width, pngData: data)
            replacement.bounds = attachment.bounds
            replacements.append((range, replacement))
        }
        for (range, attachment) in replacements {
            text.addAttribute(.attachment, value: attachment, range: range)
        }
    }

    public static func data(from attributedString: NSAttributedString) throws -> Data {
        // 勾选装饰是派生显示态：导出前剥离，否则装饰会写进 RTFD，取消勾选时也无从区分手写删除线。
        let exportable = strippingChecklistDecoration(attributedString)
        let range = NSRange(location: 0, length: exportable.length)
        let rtfd = try exportable.data(
            from: range,
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]
        )
        let styles = ParagraphEditing.paragraphRanges(in: exportable).map { paragraph in
            ParagraphEditing.style(in: exportable, at: paragraph.location).encoded
        }
        let payload: [String: Any] = [
            versionKey: 1,
            rtfdKey: rtfd,
            stylesKey: styles
        ]
        return try PropertyListSerialization.data(fromPropertyList: payload, format: .binary, options: 0)
    }

    public static func attributedString(from data: Data) throws -> NSAttributedString {
        guard
            let payload = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let rtfd = payload[rtfdKey] as? Data
        else { throw CocoaError(.fileReadCorruptFile) }

        let string = try NSAttributedString(
            data: rtfd,
            options: [.documentType: NSAttributedString.DocumentType.rtfd],
            documentAttributes: nil
        )
        guard let styles = payload[stylesKey] as? [String] else { return string }

        let mutable = NSMutableAttributedString(attributedString: string)
        restoreImageAttachments(in: mutable)
        let paragraphs = ParagraphEditing.paragraphRanges(in: mutable)
        // 段落数与样式表不一致说明文件损坏（旧版本、换行被规范化）；按序号 zip 会静默错位到邻段。
        guard styles.isEmpty || styles.count == paragraphs.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        for (paragraph, encoded) in zip(paragraphs, styles) {
            let range = ParagraphEditing.writableRange(for: paragraph, in: mutable)
            guard range.length > 0 else { continue }
            mutable.addAttribute(RichTextAttribute.paragraphStyle, value: encoded, range: range)
        }
        return mutable
    }

    /// 剥掉勾选装饰（带标记的删除线 + 标记本身），返回副本；手写删除线不受影响。
    private static func strippingChecklistDecoration(_ attributedString: NSAttributedString) -> NSAttributedString {
        let mutable = NSMutableAttributedString(attributedString: attributedString)
        let full = NSRange(location: 0, length: mutable.length)
        var decorated: [NSRange] = []
        mutable.enumerateAttribute(RichTextAttribute.checklistStrike, in: full, options: []) { value, range, _ in
            guard value != nil else { return }
            decorated.append(range)
        }
        for range in decorated {
            mutable.removeAttribute(.strikethroughStyle, range: range)
            mutable.removeAttribute(RichTextAttribute.checklistStrike, range: range)
        }
        return mutable
    }
}
