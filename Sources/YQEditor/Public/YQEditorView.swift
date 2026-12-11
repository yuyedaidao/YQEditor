import SwiftUI
import UIKit

/// SwiftUI 入口：把 `YQEditorTextView` 包装成可绑定的编辑器，并通过 `YQEditorController` 提供完整命令控制。
public struct YQEditorView: UIViewRepresentable {
    @Binding private var attributedText: NSAttributedString
    private let controller: YQEditorController?
    private let theme: YQEditorTheme
    private let localization: YQEditorLocalization
    private let onInsertImageRequest: (() -> Void)?
    private let onImageTap: ((YQImageContent) -> Void)?
    private let toolbarItems: [YQEditorToolbarItem]

    public init(
        attributedText: Binding<NSAttributedString>,
        controller: YQEditorController? = nil,
        theme: YQEditorTheme = .notes,
        localization: YQEditorLocalization = .system,
        onInsertImageRequest: (() -> Void)? = nil,
        onImageTap: ((YQImageContent) -> Void)? = nil,
        toolbarItems: [YQEditorToolbarItem] = YQEditorToolbarItem.allCases
    ) {
        self._attributedText = attributedText
        self.controller = controller
        self.theme = theme
        self.localization = localization
        self.onInsertImageRequest = onInsertImageRequest
        self.onImageTap = onImageTap
        self.toolbarItems = toolbarItems
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    public func makeUIView(context: Context) -> YQEditorTextView {
        let view = YQEditorTextView(theme: theme, localization: localization)
        view.setDocument(attributedText)
        view.onTextChange = { attributed in
            context.coordinator.updateBinding(attributed)
        }
        view.onInsertImageRequest = onInsertImageRequest
        view.onImageTap = onImageTap
        view.toolbarItems = toolbarItems
        controller?.attach(to: view)
        context.coordinator.attachedController = controller
        return view
    }

    public func updateUIView(_ uiView: YQEditorTextView, context: Context) {
        context.coordinator.parent = self
        uiView.onInsertImageRequest = onInsertImageRequest
        uiView.onImageTap = onImageTap
        if context.coordinator.attachedController !== controller {
            context.coordinator.attachedController?.detach(from: uiView)
            controller?.attach(to: uiView)
            context.coordinator.attachedController = controller
        }
        if uiView.localization != localization {
            uiView.localization = localization
        }
        if uiView.toolbarItems != toolbarItems {
            uiView.toolbarItems = toolbarItems
        }
        if uiView.theme != theme {
            uiView.theme = theme
        }
        if context.coordinator.shouldApply(attributedText, to: uiView) {
            uiView.setDocument(attributedText)
        }
    }

    public static func dismantleUIView(_ uiView: YQEditorTextView, coordinator: Coordinator) {
        coordinator.attachedController?.detach(from: uiView)
        coordinator.attachedController = nil
    }

    @MainActor
    public final class Coordinator {
        var parent: YQEditorView
        weak var attachedController: YQEditorController?
        private(set) var isEditing = false
        private var lastPublishedText: NSAttributedString?

        init(_ parent: YQEditorView) {
            self.parent = parent
        }

        func updateBinding(_ attributed: NSAttributedString) {
            isEditing = true
            lastPublishedText = attributed
            parent.attributedText = attributed
            isEditing = false
        }

        /// SwiftUI 可能在回写 binding 后的另一个更新周期才调用 `updateUIView`。
        /// 优先以 O(1) 引用相等判断拦截编辑器自己刚发布的快照，避免每次按键都做 O(N) 全文比对。
        func shouldApply(_ attributed: NSAttributedString, to view: YQEditorTextView) -> Bool {
            guard !isEditing else { return false }
            if let lastPublishedText {
                if lastPublishedText === attributed {
                    return false
                }
                if lastPublishedText.length == attributed.length,
                   lastPublishedText.isEqual(to: attributed) {
                    return false
                }
            }
            return view.textStorage.length != attributed.length
                || !view.textStorage.isEqual(to: attributed)
        }
    }
}
