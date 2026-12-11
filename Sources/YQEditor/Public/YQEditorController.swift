import Combine
import Foundation
import UIKit

/// SwiftUI 与 UIKit 通用的编辑器控制器。
///
/// 统一提供格式命令、图片插入、文档替换、焦点控制、RTFD 导出以及实时 `YQEditorState` / 聚焦态订阅，
/// 彻底取代易触发状态重绘告警的 `@Binding` 乒乓模式。
@MainActor
public final class YQEditorController: ObservableObject {
    /// `YQEditorController` 操作错误。
    public enum Error: Swift.Error, LocalizedError, Sendable {
        /// 控制器尚未绑定到任何 `YQEditorView` / `YQEditorTextView`。
        case editorNotAttached

        public var errorDescription: String? {
            switch self {
            case .editorNotAttached:
                return "YQEditorController is not attached to an editor view."
            }
        }
    }

    /// 实时同步的选区与工具条状态快照（如 `canUndo`、`canRedo`、`textStyle`、`listKind`、`emphases`）。
    @Published public private(set) var state = YQEditorState()
    /// 编辑区当前是否处于第一响应者（聚焦）状态。
    @Published public private(set) var isFocused = false

    private weak var editorView: YQEditorTextView?
    /// 视图尚未挂载前收到的操作会暂存于此，待 `attach(to:)` 后按 FIFO 顺序补发。
    private var pendingActions: [(YQEditorTextView) -> Void] = []

    public init() {}

    /// 当前是否已绑定到编辑器视图。
    public var isAttached: Bool { editorView != nil }

    // MARK: - 编辑动作

    public func perform(_ command: YQEditorCommand) {
        enqueueOrExecute { $0.perform(command) }
    }

    public func insertImage(_ image: UIImage) {
        enqueueOrExecute { $0.insertImage(image) }
    }

    public func insertImage(fileURL: URL) {
        enqueueOrExecute { $0.insertImage(fileURL: fileURL) }
    }

    public func insertImage(originalData: Data) {
        enqueueOrExecute { $0.insertImage(originalData: originalData) }
    }

    public func insertImage(source: YQImageDataSource) {
        enqueueOrExecute { $0.insertImage(source: source) }
    }

    public func setDocument(_ attributedString: NSAttributedString) {
        enqueueOrExecute { $0.setDocument(attributedString) }
    }

    public func beginEditing() {
        enqueueOrExecute { _ = $0.becomeFirstResponder() }
    }

    public func endEditing() {
        enqueueOrExecute { _ = $0.resignFirstResponder() }
    }

    /// 将当前编辑器文档导出为可落盘的二进制数据（RTFD + 段落样式表）。
    public func exportDocumentData() throws -> Data {
        guard let editorView else {
            throw YQEditorController.Error.editorNotAttached
        }
        return try YQEditorDocument.data(from: editorView.document)
    }

    // MARK: - 视图绑定（内部与 UIKit 复用）

    public func attach(to view: YQEditorTextView) {
        if let existing = editorView, existing !== view {
            detach(from: existing)
        }
        editorView = view
        view.onStateChange = { [weak self] newState in
            self?.state = newState
        }
        view.onFocusChange = { [weak self] focused in
            self?.isFocused = focused
        }
        state = view.currentState
        isFocused = view.isFirstResponder

        if !pendingActions.isEmpty {
            let queued = pendingActions
            pendingActions.removeAll()
            for action in queued {
                action(view)
            }
        }
    }

    public func detach(from view: YQEditorTextView) {
        guard editorView === view else { return }
        view.onStateChange = nil
        view.onFocusChange = nil
        editorView = nil
        isFocused = false
    }

    private func enqueueOrExecute(_ action: @escaping (YQEditorTextView) -> Void) {
        if let editorView {
            action(editorView)
        } else {
            pendingActions.append(action)
        }
    }
}
