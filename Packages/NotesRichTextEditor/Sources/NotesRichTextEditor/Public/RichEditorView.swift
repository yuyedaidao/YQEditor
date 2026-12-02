import SwiftUI
import UIKit

/// SwiftUI 入口：把 `RichEditorTextView` 包装成可绑定的编辑器。
public struct RichEditorView: UIViewRepresentable {
    @Binding private var attributedText: NSAttributedString
    private let theme: EditorTheme
    private let imageToInsert: Binding<UIImage?>?
    private let onInsertImageRequest: (() -> Void)?

    public init(
        attributedText: Binding<NSAttributedString>,
        theme: EditorTheme = .notes,
        imageToInsert: Binding<UIImage?>? = nil,
        onInsertImageRequest: (() -> Void)? = nil
    ) {
        self._attributedText = attributedText
        self.theme = theme
        self.imageToInsert = imageToInsert
        self.onInsertImageRequest = onInsertImageRequest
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
        return view
    }

    public func updateUIView(_ uiView: RichEditorTextView, context: Context) {
        context.coordinator.parent = self
        uiView.onInsertImageRequest = onInsertImageRequest
        if uiView.document != attributedText, !context.coordinator.isEditing {
            uiView.setDocument(attributedText)
        }
        if let imageToInsert, let image = imageToInsert.wrappedValue {
            uiView.insertImage(image)
            DispatchQueue.main.async { imageToInsert.wrappedValue = nil }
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
