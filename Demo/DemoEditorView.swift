import NotesRichTextEditor
import PhotosUI
import SwiftUI
import UIKit

/// 单页编辑器 Demo：验证段落样式、强调、列表、清单、图片、撤销与中文输入。
struct DemoEditorView: View {
    @State private var text = DemoContent.sample
    @State private var imageToInsert: UIImage?
    @State private var pickerItem: PhotosPickerItem?
    @State private var isPickerPresented = false
    @State private var isInspectorPresented = false

    private let theme = EditorTheme.notes

    var body: some View {
        NavigationStack {
            RichEditorView(
                attributedText: $text,
                theme: theme,
                imageToInsert: $imageToInsert,
                onInsertImageRequest: { isPickerPresented = true }
            )
            .navigationTitle("备忘录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        isPickerPresented = true
                    } label: {
                        Image(systemName: "photo.badge.plus")
                    }
                    .accessibilityLabel("插入图片")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        isInspectorPresented.toggle()
                    } label: {
                        Image(systemName: "info.circle")
                    }
                    .accessibilityLabel("内容检查")
                }
            }
            .photosPicker(isPresented: $isPickerPresented, selection: $pickerItem, matching: .images)
            .onChange(of: pickerItem) { _, item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let image = UIImage(data: data) {
                        imageToInsert = image
                    }
                    pickerItem = nil
                }
            }
            .sheet(isPresented: $isInspectorPresented) {
                ContentInspector(attributedText: text, theme: theme)
            }
        }
    }
}

/// 展示 SDK 对外契约：文档是 `NSAttributedString`，段落属性可直接读取。
private struct ContentInspector: View {
    let attributedText: NSAttributedString
    let theme: EditorTheme

    var body: some View {
        NavigationStack {
            List {
                Section("段落") {
                    ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(.footnote, design: .monospaced))
                    }
                }
                Section("序列化") {
                    Text("RTFD 字节数：\(rtfdSize)")
                        .font(.system(.footnote, design: .monospaced))
                }
            }
            .navigationTitle("内容检查")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var paragraphs: [String] {
        ParagraphEditing.paragraphRanges(in: attributedText).map { range in
            let style = ParagraphEditing.style(in: attributedText, at: range.location)
            let body = (attributedText.string as NSString)
                .substring(with: range)
                .trimmingCharacters(in: .newlines)
            return "\(style.textStyle) · \(style.listKind) · L\(style.indentLevel) · \(body.isEmpty ? "∅" : body)"
        }
    }

    private var rtfdSize: Int {
        (try? RichTextDocument.data(from: attributedText).count) ?? 0
    }
}

private enum DemoContent {
    static var sample: NSAttributedString {
        let lines: [(String, ParagraphStyle.TextStyle)] = [
            ("文本编辑器 SDK", .title),
            ("段落样式、强调、列表、清单与图片，全部基于 TextKit 2。", .body),
            ("段落样式", .heading),
            ("标题、副标题、小标题、正文与等宽样式都能在键盘上方格式菜单切换。", .subheading),
            ("列表与清单", .heading),
            ("试试格式菜单里的项目符号列表、短划线列表、编号列表与核对清单；回车延续，空项回车退出。", .body),
            ("图片", .heading),
            ("点右上角或工具条的图片按钮插入照片，选中图片后可拖拽角点缩放。", .body)
        ]
        let result = NSMutableAttributedString()
        for (text, textStyle) in lines {
            let style = ParagraphStyle(textStyle: textStyle)
            let line = NSMutableAttributedString(
                string: text + "\n",
                attributes: [
                    .font: EditorTheme.notes.font(for: textStyle, contentSizeCategory: .large),
                    .foregroundColor: EditorTheme.notes.textColor
                ]
            )
            ParagraphEditing.applyParagraphStyle(
                style,
                to: line,
                range: NSRange(location: 0, length: line.length),
                theme: .notes
            )
            result.append(line)
        }
        return result
    }
}
