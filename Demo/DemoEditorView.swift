import NotesRichTextEditor
import PhotosUI
import SwiftUI
import UIKit

/// 单页编辑器 Demo：验证段落样式、强调、列表、清单、图片、撤销与中文输入。
struct DemoEditorView: View {
    @State private var text = DemoContent.sample
    @State private var imageToInsert: UIImage?
    @State private var imageDataToInsert: Data?
    @State private var pickerItem: PhotosPickerItem?
    @State private var isPickerPresented = false
    @State private var isInspectorPresented = false
    @State private var viewedImage: UIImage?
    @State private var pendingLargeImages: [Data]?

    private let theme = EditorTheme.notes

    var body: some View {
        NavigationStack {
            RichEditorView(
                attributedText: $text,
                theme: theme,
                imageToInsert: $imageToInsert,
                imageDataToInsert: $imageDataToInsert,
                onInsertImageRequest: { isPickerPresented = true },
                onImageTap: { image in viewedImage = image }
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
                        insertTwoLargeImages()
                    } label: {
                        Image(systemName: "square.stack.3d.up")
                    }
                    .accessibilityLabel("插入两张测试大图")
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
                    // 相册直接给原始压缩数据；编辑器会据此生成缩略图并保留原图，
                    // 避免主线程再次编码大图。
                    if let data = try? await item.loadTransferable(type: Data.self),
                       UIImage(data: data) != nil {
                        imageDataToInsert = data
                    }
                    pickerItem = nil
                }
            }
            .onChange(of: imageDataToInsert) { _, data in
                // 编辑器消费一批数据后通过 binding 置空；此时再排下一张，
                // 避免两张图在同一个 SwiftUI 事务里同时解码。
                guard data == nil, pendingLargeImages != nil else { return }
                insertTwoLargeImagesIfNeeded()
            }
            .sheet(isPresented: $isInspectorPresented) {
                ContentInspector(attributedText: text, theme: theme)
            }
            .fullScreenCover(
                isPresented: Binding(
                    get: { viewedImage != nil },
                    set: { isPresented in
                        if !isPresented { viewedImage = nil }
                    }
                )
            ) {
                if let viewedImage {
                    ImageViewer(image: viewedImage)
                }
            }
        }
    }

    /// 测试入口：生成两张 4000×3000 的压缩图，复现滚动绘制压力。
    private func insertTwoLargeImages() {
        pendingLargeImages = [
            makeLargeTestImageData(seed: 0),
            makeLargeTestImageData(seed: 1)
        ]
        insertTwoLargeImagesIfNeeded()
    }

    private func insertTwoLargeImagesIfNeeded() {
        guard var pendingLargeImages, !pendingLargeImages.isEmpty else { return }
        let data = pendingLargeImages.removeFirst()
        self.pendingLargeImages = pendingLargeImages.isEmpty ? nil : pendingLargeImages
        imageDataToInsert = data
    }

    private func makeLargeTestImageData(seed: Int) -> Data {
        let size = CGSize(width: 4000, height: 3000)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let colors: [UIColor] = [.systemTeal, .systemOrange]
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            colors[seed % colors.count].setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor.white.withAlphaComponent(0.35).setFill()
            context.fill(CGRect(x: 160, y: 160, width: 3680, height: 2680))
        }
        return image.jpegData(compressionQuality: 0.92) ?? Data()
    }
}

/// 全屏原图查看器：编辑器只显示缩略图，这里才解码并展示完整原图。
private struct ImageViewer: View {
    let image: UIImage
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()

            GeometryReader { proxy in
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .scaleEffect(scale)
                    .offset(offset)
                    .gesture(
                        MagnificationGesture()
                            .onChanged { value in
                                // 1x 为适配屏幕，最大放大 4x，避免无意义地放大过多。
                                scale = min(max(lastScale * value, 1), 4)
                            }
                            .onEnded { _ in
                                lastScale = scale
                                if scale <= 1 {
                                    offset = .zero
                                    lastOffset = .zero
                                }
                            }
                    )
                    .simultaneousGesture(
                        DragGesture()
                            .onChanged { value in
                                guard scale > 1 else { return }
                                offset = CGSize(
                                    width: lastOffset.width + value.translation.width,
                                    height: lastOffset.height + value.translation.height
                                )
                            }
                            .onEnded { _ in
                                lastOffset = offset
                            }
                    )
                    .onTapGesture(count: 2) {
                        // 双击在适配与 2.5x 之间切换，符合常见的系统图片查看习惯。
                        if scale > 1 {
                            scale = 1
                            offset = .zero
                            lastOffset = .zero
                        } else {
                            scale = 2.5
                        }
                        lastScale = scale
                    }
            }
            .ignoresSafeArea()

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.black.opacity(0.45), in: Circle())
            }
            .padding(.top, 12)
            .padding(.leading, 16)
            .accessibilityLabel("关闭")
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
            ("点右上角或工具条的图片按钮插入照片，图片会按编辑区宽度等比显示，可从文本菜单删除。", .body)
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
