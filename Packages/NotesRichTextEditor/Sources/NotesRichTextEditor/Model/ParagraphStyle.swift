import UIKit

/// 段落样式与属性键：SDK 对外暴露的全部格式语义。
public enum RichTextAttribute {
    /// 段落样式属性键，值为 `ParagraphStyle.encoded`（字符串，保证 RTFD 往返安全）。
    public static let paragraphStyle = NSAttributedString.Key("com.yq.notes.paragraphStyle")
    /// 附件语义标记，用于区分图片与清单圆点。
    public static let attachmentKind = NSAttributedString.Key("com.yq.notes.attachmentKind")

    public enum AttachmentKind: String {
        case image
        case checklist
    }
}

/// 段落样式：文本样式与列表类型正交（列表内可保留文本样式）。
public struct ParagraphStyle: Hashable, Sendable {
    public enum TextStyle: String, CaseIterable, Sendable {
        case title, subheading, heading, body, monospaced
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
        let range = NSRange(location: 0, length: attributedString.length)
        let rtfd = try attributedString.data(
            from: range,
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]
        )
        let styles = ParagraphEditing.paragraphRanges(in: attributedString).map { paragraph in
            ParagraphEditing.style(in: attributedString, at: paragraph.location).encoded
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
        for (paragraph, encoded) in zip(ParagraphEditing.paragraphRanges(in: mutable), styles) {
            let range = ParagraphEditing.writableRange(for: paragraph, in: mutable)
            guard range.length > 0 else { continue }
            mutable.addAttribute(RichTextAttribute.paragraphStyle, value: encoded, range: range)
        }
        return mutable
    }
}
