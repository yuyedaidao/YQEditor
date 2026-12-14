import ImageIO
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import YQEditor

/// 单页编辑器 Demo：验证段落样式、强调、列表、清单、图片、撤销与中文输入。
struct DemoEditorView: View {
    @State private var text = NSAttributedString()
    @StateObject private var controller = YQEditorController()
    @State private var pickerItem: PhotosPickerItem?
    @State private var isPickerPresented = false
    @State private var isInspectorPresented = false
    @State private var viewedImage: UIImage?
    @State private var isGeneratingLargeImages = false

    private let theme = YQEditorTheme.notes

    var body: some View {
        NavigationStack {
            YQEditorView(
                attributedText: $text,
                controller: controller,
                theme: theme,
                onInsertImageRequest: { isPickerPresented = true },
                onImageTap: { content in
                    Task {
                        let image = await Task.detached(priority: .userInitiated) {
                            content.decodedOriginalImage()
                        }.value
                        if let image {
                            viewedImage = image
                        }
                    }
                }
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
                    // 相册直接拿原始压缩数据并落盘为临时文件，经由 YQEditorController 直接插入，
                    // 既避免主线程重新编码，也不让高清原图常驻内存。
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let source = await Task.detached(priority: .userInitiated, operation: {
                           Self.persistTemporaryImage(data: data)
                       }).value
                    {
                        controller.insertImage(source: source)
                    }
                    pickerItem = nil
                }
            }
            .sheet(isPresented: $isInspectorPresented) {
                ContentInspector(attributedText: text, theme: theme)
            }
            .fullScreenCover(
                isPresented: Binding(
                    get: { viewedImage != nil },
                    set: { isPresented in
                        if !isPresented {
                            viewedImage = nil
                        }
                    }
                )
            ) {
                if let viewedImage {
                    ImageViewer(image: viewedImage)
                }
            }
        }
    }

    /// 测试入口：在后台生成两张 4000×3000 的压缩图并落盘，通过控制器直接插入。
    private func insertTwoLargeImages() {
        guard !isGeneratingLargeImages else { return }
        isGeneratingLargeImages = true
        Task {
            let images = await Task.detached(priority: .userInitiated) {
                [
                    Self.persistTemporaryImage(data: Self.makeLargeTestImageData(seed: 0)),
                    Self.persistTemporaryImage(data: Self.makeLargeTestImageData(seed: 1)),
                ].compactMap { $0 }
            }.value
            for source in images {
                controller.insertImage(source: source)
            }
            isGeneratingLargeImages = false
        }
    }

    private nonisolated static func persistTemporaryImage(data: Data) -> YQImageDataSource? {
        guard !data.isEmpty else { return nil }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("YQEditorDemoImages", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let fileURL = directory.appendingPathComponent("\(UUID().uuidString).img")
            try data.write(to: fileURL, options: .atomic)
            return .file(fileURL)
        } catch {
            return .data(data)
        }
    }

    private nonisolated static func makeLargeTestImageData(seed: Int) -> Data {
        let width = 4000
        let height = 3000
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            return Data()
        }

        let colors: [[CGFloat]] = [
            [0.0, 0.72, 0.72, 1.0],
            [1.0, 0.58, 0.0, 1.0],
        ]
        guard let fill = CGColor(
            colorSpace: colorSpace,
            components: colors[seed % colors.count]
        ), let inset = CGColor(
            colorSpace: colorSpace,
            components: [1.0, 1.0, 1.0, 0.35]
        ) else {
            return Data()
        }

        context.setFillColor(fill)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(inset)
        context.fill(CGRect(x: 160, y: 160, width: 3680, height: 2680))

        guard let image = context.makeImage() else { return Data() }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return Data()
        }
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else { return Data() }
        return data as Data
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
    let theme: YQEditorTheme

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
        YQParagraphEditing.paragraphRanges(in: attributedText).map { range in
            let style = YQParagraphEditing.style(in: attributedText, at: range.location)
            let body = (attributedText.string as NSString)
                .substring(with: range)
                .trimmingCharacters(in: .newlines)
            return "\(style.textStyle) · \(style.listKind) · L\(style.indentLevel) · \(body.isEmpty ? "∅" : body)"
        }
    }

    private var rtfdSize: Int {
        (try? YQEditorDocument.data(from: attributedText).count) ?? 0
    }
}

private enum DemoContent {
    static var sample: NSAttributedString {
        let lines: [(String, YQParagraphStyle.TextStyle)] = [
            ("文本编辑器 SDK", .title),
            ("段落样式、强调、列表、清单与图片，全部基于 TextKit 2。", .body),
            ("段落样式", .heading),
            ("标题、副标题、小标题、正文与等宽样式都能在键盘上方格式菜单切换。", .subheading),
            ("列表与清单", .heading),
            ("试试格式菜单里的项目符号列表、短划线列表、编号列表与核对清单；回车延续，空项回车退出。", .body),
            ("图片", .heading),
            ("点右上角或工具条的图片按钮插入照片，图片会按编辑区宽度等比显示，可从文本菜单删除。", .body),
        ]
        let result = NSMutableAttributedString()
        for (text, textStyle) in lines {
            let style = YQParagraphStyle(textStyle: textStyle)
            let line = NSMutableAttributedString(
                string: text + "\n",
                attributes: [
                    .font: YQEditorTheme.notes.font(for: textStyle, contentSizeCategory: .large),
                    .foregroundColor: YQEditorTheme.notes.textColor,
                ]
            )
            YQParagraphEditing.applyParagraphStyle(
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
