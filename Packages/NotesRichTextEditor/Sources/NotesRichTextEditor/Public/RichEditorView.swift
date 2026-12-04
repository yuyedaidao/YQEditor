import SwiftUI
import UIKit

/// SwiftUI 入口：把 `RichEditorTextView` 包装成可绑定的编辑器。
public struct RichEditorView: UIViewRepresentable {
    @Binding private var attributedText: NSAttributedString
    private let theme: EditorTheme
    private let imageToInsert: Binding<UIImage?>?
    private let onInsertImageRequest: (() -> Void)?
    private let toolbarItems: [ToolbarItem]

    public init(
        attributedText: Binding<NSAttributedString>,
        theme: EditorTheme = .notes,
        imageToInsert: Binding<UIImage?>? = nil,
        onInsertImageRequest: (() -> Void)? = nil,
        toolbarItems: [ToolbarItem] = ToolbarItem.allCases
    ) {
        self._attributedText = attributedText
        self.theme = theme
        self.imageToInsert = imageToInsert
        self.onInsertImageRequest = onInsertImageRequest
        self.toolbarItems = toolbarItems
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    public func makeUIView(context: Context) -> RichEditorTextView {
        let view = RichEditorTextView(theme: theme)
        view.setDocument(attributedText)
        view.onTextChange = { attributed in
            context.coordinator.updateBinding(attributed)
        }
        view.onInsertImageRequest = onInsertImageRequest
        view.toolbarItems = toolbarItems
        return view
    }

    public func updateUIView(_ uiView: RichEditorTextView, context: Context) {
        context.coordinator.parent = self
        uiView.onInsertImageRequest = onInsertImageRequest
        if uiView.toolbarItems != toolbarItems {
            uiView.toolbarItems = toolbarItems
        }
        if uiView.theme != theme {
            uiView.theme = theme
        }
        // 每次按键 binding 都会回写：先比长度短路，长度变了就不必做全文档（含图片数据）深比较。
        let needsReload = uiView.textStorage.length != attributedText.length
            || !uiView.textStorage.isEqual(to: attributedText)
        if needsReload, !context.coordinator.isEditing {
            uiView.setDocument(attributedText)
        }
        // 必须同步置空：插入会触发 onTextChange → 重绘 → 再进 updateUIView，
        // 延迟清空会让同一次重绘里把同一张图插入两次。
        if let imageToInsert, let image = imageToInsert.wrappedValue {
            uiView.insertImage(image)
            imageToInsert.wrappedValue = nil
        }
    }

    @MainActor
    public final class Coordinator {
        var parent: RichEditorView
        private(set) var isEditing = false

        init(_ parent: RichEditorView) {
            self.parent = parent
        }

        func updateBinding(_ attributed: NSAttributedString) {
            isEditing = true
            parent.attributedText = attributed
            isEditing = false
        }
    }
}
