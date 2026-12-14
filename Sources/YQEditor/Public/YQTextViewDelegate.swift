import Foundation
import UIKit

/// `YQTextView` 的强类型事件代理协议。
///
/// 所有回调均以 `YQTextView` 及 SDK 值类型为参数，不暴露底层 `UITextView` / `UIScrollView`，
/// 避免宿主误改底层代理或排版存储。全部方法均在协议扩展中提供空默认实现，按需覆写即可。
@MainActor
public protocol YQTextViewDelegate: AnyObject {
    /// 编辑区成为第一响应者（开始编辑）时触发。
    func textViewDidBeginEditing(_ textView: YQTextView)
    /// 编辑区失去第一响应者（结束编辑）时触发。
    func textViewDidEndEditing(_ textView: YQTextView)
    /// 文档内容发生变化（用户输入、格式命令、撤销/重做、清单勾选、插入图片）时触发。
    func textView(_ textView: YQTextView, didChangeDocument document: NSAttributedString)
    /// 当前光标/选区对应的工具条状态快照变化时触发。
    func textView(_ textView: YQTextView, didChangeState state: YQEditorState)
    /// 光标或选区范围发生变化时触发。
    func textView(_ textView: YQTextView, didChangeSelection range: NSRange)
    /// 用户点击工具条「插入图片」按钮时触发，由宿主拉起相册/相机。
    func textViewDidRequestInsertImage(_ textView: YQTextView)
    /// 用户单击正文中的图片附件时触发，返回按需读取原图的句柄。
    func textView(_ textView: YQTextView, didTapImage content: YQImageContent)
    /// 编辑区发生滚动时触发。
    func textViewDidScroll(_ textView: YQTextView)
    /// 用户开始拖拽滚动编辑区时触发。
    func textViewWillBeginDragging(_ textView: YQTextView)
    /// 用户结束拖拽编辑区时触发。
    func textViewDidEndDragging(_ textView: YQTextView, willDecelerate decelerate: Bool)
    /// 编辑区惯性减速滚动停止时触发。
    func textViewDidEndDecelerating(_ textView: YQTextView)
}

public extension YQTextViewDelegate {
    func textViewDidBeginEditing(_: YQTextView) {}
    func textViewDidEndEditing(_: YQTextView) {}
    func textView(_: YQTextView, didChangeDocument _: NSAttributedString) {}
    func textView(_: YQTextView, didChangeState _: YQEditorState) {}
    func textView(_: YQTextView, didChangeSelection _: NSRange) {}
    func textViewDidRequestInsertImage(_: YQTextView) {}
    func textView(_: YQTextView, didTapImage _: YQImageContent) {}
    func textViewDidScroll(_: YQTextView) {}
    func textViewWillBeginDragging(_: YQTextView) {}
    func textViewDidEndDragging(_: YQTextView, willDecelerate _: Bool) {}
    func textViewDidEndDecelerating(_: YQTextView) {}
}
