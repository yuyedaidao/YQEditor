import UIKit

/// 编辑区内核视图：承载 TextKit 2 排版、格式命令、工具条与图片附件交互。
@MainActor
public final class RichEditorTextView: UITextView, UITextViewDelegate, UIGestureRecognizerDelegate {
    public var theme: EditorTheme {
        didSet { applyTheme(previous: oldValue) }
    }

    /// 内容变更回调（用户输入、格式命令、撤销都会触发）。
    public var onTextChange: ((NSAttributedString) -> Void)?
    /// 请求插入图片：由宿主决定来源（相册、相机等）。
    public var onInsertImageRequest: (() -> Void)?
    /// 用户点击正文图片时回调完整原图，由宿主展示查看器。
    public var onImageTap: ((UIImage) -> Void)?

    private let session: TextEditingSession
    private let toolbar = FormatToolbar()

    /// 工具条上摆哪些按钮，默认全摆。宿主可只挑一部分（顺序即显示顺序）。
    public var toolbarItems: [ToolbarItem] = ToolbarItem.allCases {
        didSet {
            toolbar.setItems(toolbarItems)
            refreshToolbarState()
        }
    }
    /// 系统格式面板：首次点击「格式」才创建，避免每次进页面都构一次配置。
    private lazy var formatPanel = TextFormattingPanel(
        theme: theme,
        contentSizeCategory: traitCollection.preferredContentSizeCategory
    )
    private var isSyncing = false

    /// 无窗口的视图不会创建撤销管理器；单测与宿主可经此注入。
    var undoManagerOverride: UndoManager?

    private var activeUndoManager: UndoManager? { undoManagerOverride ?? undoManager }

    /// 清单圆点点击手势。保存引用，供代理区分它与文本视图自身的滚动手势。
    private lazy var checklistTapGesture = makeChecklistTapGesture()

    /// 上次图片重排使用的宽度。宽度没变时跳过附件遍历，避免长文档在每次布局都全量扫描。
    private var lastImageLayoutWidth: CGFloat = 0

    public init(theme: EditorTheme = .notes) {
        self.theme = theme
        self.session = TextEditingSession(theme: theme)
        // 不要用 `super.init(usingTextLayoutManager:)`：Swift 把它当成实例初始化器，
        // 实际是类工厂方法 `+textViewUsingTextLayoutManager:`，运行时会 unrecognized selector。
        // iOS 16 起 UITextView 默认就是 TextKit 2，只要不访问 `.layoutManager` 就不会回落。
        super.init(frame: .zero, textContainer: nil)
        delegate = self
        inputAccessoryView = toolbar
        toolbar.onCommand = { [weak self] command in self?.perform(command) }
        toolbar.onShowFormatPanel = { [weak self] in self?.presentFormatPanel() }
        backgroundColor = theme.backgroundColor
        textContainerInset = UIEdgeInsets(top: 16, left: 16, bottom: 24, right: 16)
        // 只设 textContainerInset 不会扩大可滚动范围，最后一行会被键盘上的工具条压住。
        // 同步补齐 contentInset.bottom，给文末留出可上滚的余量。
        contentInset.bottom = textContainerInset.bottom
        self.theme = theme
        applyTheme()
        addGestureRecognizer(checklistTapGesture)
        accessibilityLabel = EditorStrings.editorLabel
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: RichEditorTextView, _) in
            view.handleContentSizeCategoryChange()
        }
        refreshToolbarState()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - 文档

    public var document: NSAttributedString {
        get { textStorage.attributedSubstring(from: NSRange(location: 0, length: textStorage.length)) }
        set { setDocument(newValue) }
    }

    public func setDocument(_ attributedString: NSAttributedString) {
        session.setDocument(attributedString)
        syncFromSession()
        // 换了文档就不能再撤销回去，否则撤销会把上一篇内容贴进当前文档。
        activeUndoManager?.removeAllActions()
    }

    // MARK: - 命令

    public func perform(_ command: EditorCommand) {
        guard markedTextRange == nil else { return }
        let selection = selectedRange

        switch command {
        case .setTextStyle(let textStyle):
            session.setTextStyle(textStyle, in: selection)
        case .setList(let listKind):
            session.setList(listKind, in: selection)
        case .toggleEmphasis(let emphasis):
            session.toggleEmphasis(emphasis, in: selection)
        case .setTextColor(let color):
            session.setTextColor(color, in: selection)
        case .indent(let delta):
            session.indent(delta: delta, in: selection)
        case .insertImage:
            onInsertImageRequest?()
            return
        case .undo:
            activeUndoManager?.undo()
            syncSessionFromView()
            refreshToolbarState()
            return
        case .redo:
            activeUndoManager?.redo()
            syncSessionFromView()
            refreshToolbarState()
            return
        }

        syncFromSession()
        recordUndo(beforeSelection: selection)
        notifyChange()
        refreshToolbarState()
    }

    /// 插入图片（独占一段），宿主拿到图片后调用。
    public func insertImage(_ image: UIImage) {
        insertImage(originalData: nil, image: image)
    }

    /// 插入相册原始数据；优先保留原文件，避免主线程再次编码大图。
    public func insertImage(originalData: Data) {
        insertImage(originalData: originalData, image: nil)
    }

    private func insertImage(originalData: Data?, image: UIImage?) {
        guard markedTextRange == nil else { return }
        let selection = selectedRange
        let caret: Int
        if let originalData {
            caret = session.insertImage(
                originalData: originalData,
                at: selection,
                maxWidth: imageAvailableWidth
            )
        } else if let image {
            caret = session.insertImage(
                image,
                at: selection,
                maxWidth: imageAvailableWidth
            )
        } else {
            return
        }
        syncFromSession()
        selectedRange = NSRange(location: min(caret, textStorage.length), length: 0)
        recordUndo(beforeSelection: selection)
        notifyChange()
        refreshToolbarState()
    }

    // MARK: - 工具条状态

    private func refreshToolbarState() {
        let selection = selectedRange
        var state = EditorState()
        let paragraphLocation = min(selection.location, max(textStorage.length - 1, 0))
        let style = session.style(at: paragraphLocation)
        state.textStyle = style.textStyle
        state.listKind = style.listKind
        state.indentLevel = style.indentLevel
        // 光标处没有选区时用前一个字符的属性代表当前位置，否则按钮永远不高亮。
        let probe = selection.length > 0
            ? selection
            : NSRange(location: max(selection.location - 1, 0), length: 1)
        state.emphases = emphases(in: probe)
        state.canUndo = activeUndoManager?.canUndo ?? false
        state.canRedo = activeUndoManager?.canRedo ?? false
        toolbar.update(state: state)
        pushPanelState()
    }

    private func emphases(in probe: NSRange) -> Set<ParagraphEditing.Emphasis> {
        var result: Set<ParagraphEditing.Emphasis> = []
        for emphasis in ParagraphEditing.Emphasis.allCases where session.hasEmphasis(emphasis, in: probe) {
            result.insert(emphasis)
        }
        return result
    }

    // MARK: - 同步

    private func syncFromSession() {
        guard !isSyncing, markedTextRange == nil else { return }
        isSyncing = true
        let selection = selectedRange
        textStorage.setAttributedString(session.text)
        selectedRange = NSRange(
            location: min(selection.location, textStorage.length),
            length: min(selection.length, max(textStorage.length - min(selection.location, textStorage.length), 0))
        )
        isSyncing = false
        updateTypingAttributes()
        // 整段替换后附件可能是新实例；下一次布局必须重新套用当前宽度，
        // 不能因为宽度没变就沿用旧缓存尺寸。
        lastImageLayoutWidth = 0
        // 换文档时视图尺寸没变，系统不会重新走 layoutSubviews；这里主动重排一次，
        // 保证 RTFD 载入的图片不会停留在序列化时的旧尺寸。
        updateImageAttachmentsForCurrentWidth(force: true)
    }

    private func syncSessionFromView() {
        guard !isSyncing else { return }
        isSyncing = true
        session.setDocumentWithoutNormalizing(textStorage.attributedSubstring(from: NSRange(location: 0, length: textStorage.length)))
        isSyncing = false
    }

    private func notifyChange() {
        onTextChange?(document)
    }

    private func updateTypingAttributes() {
        var attributes: [NSAttributedString.Key: Any] = [
            .font: theme.font(
                for: session.style(at: selectedRange.location).textStyle,
                contentSizeCategory: traitCollection.preferredContentSizeCategory
            ),
            .foregroundColor: theme.textColor
        ]
        if textStorage.length > 0 {
            let location = min(selectedRange.location, textStorage.length - 1)
            let existing = textStorage.attributes(at: location, effectiveRange: nil)
            if let paragraphStyle = existing[.paragraphStyle] { attributes[.paragraphStyle] = paragraphStyle }
            if let encoded = existing[RichTextAttribute.paragraphStyle] { attributes[RichTextAttribute.paragraphStyle] = encoded }
            // 继续输入的颜色跟着光标处的字走，否则自定义色一按键盘就丢。
            if let color = existing[.foregroundColor] as? UIColor { attributes[.foregroundColor] = color }
        }
        typingAttributes = attributes
    }

    // MARK: - 格式面板

    private func presentFormatPanel() {
        guard let presenter = presentingController else { return }
        let panel = formatPanel
        panel.onCommand = { [weak self] command in self?.perform(command) }
        panel.onFinish = { [weak self] in self?.resumeEditingAfterPanel() }
        // 参考图里面板出现时键盘是收起的。
        resignFirstResponder()
        pushPanelState(force: true)
        panel.present(from: presenter)
    }

    /// 面板关闭后把焦点还给正文，键盘与光标回到原处。
    private func resumeEditingAfterPanel() {
        // sheet 还在收，同步 becomeFirstResponder 会被移除中的键盘窗口吞掉，等 dismiss 落地再要焦点。
        formatPanel.dismiss(animated: false) { [weak self] in self?.becomeFirstResponder() }
    }

    /// 面板可见时把光标处状态推回去，样式条与粗体/斜体按钮才会显示当前值。
    private func pushPanelState(force: Bool = false) {
        // 呈现前也得推一次：present 是异步的，那时 presentingViewController 还是 nil。
        guard force || formatPanel.viewController.presentingViewController != nil else { return }
        let selection = selectedRange
        let probe = NSIntersectionRange(
            selection.length > 0 ? selection : NSRange(location: max(selection.location - 1, 0), length: 1),
            NSRange(location: 0, length: textStorage.length)
        )
        var descriptor: UITextFormattingViewController.FormattingDescriptor
        if probe.length > 0 {
            descriptor = UITextFormattingViewController.FormattingDescriptor(string: textStorage, range: probe)
        } else {
            descriptor = UITextFormattingViewController.FormattingDescriptor(attributes: typingAttributes)
        }
        // 样式来自我们自己的段落模型，系统自己推断不出来。
        descriptor.formattingStyleKey = session.style(at: min(selection.location, max(textStorage.length - 1, 0))).textStyle.rawValue
        formatPanel.update(descriptor: descriptor, emphases: emphases(in: probe))
    }

    private var presentingController: UIViewController? {
        var top = window?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }

    // MARK: - 撤销

    /// 撤销记录里的局部快照：范围 + 该范围内容 + 当时选区。
    private struct Snapshot {
        let range: NSRange
        let text: NSAttributedString
        let selection: NSRange
    }

    /// `registerUndo` 的 object 必须是引用类型，用它承载一对正反快照。
    private final class UndoRecord: NSObject {
        let target: Snapshot
        let inverse: Snapshot

        init(target: Snapshot, inverse: Snapshot) {
            self.target = target
            self.inverse = inverse
            super.init()
        }
    }

    /// 把刚执行完的命令注册为撤销记录：只拷受影响段落，不再复制整份文档。
    private func recordUndo(beforeSelection: NSRange) {
        guard let edit = session.lastEdit, let undoManager = activeUndoManager else { return }
        let afterText = textStorage.attributedSubstring(from: clamp(edit.after))
        // target 作用于命令之后的文档，所以用 `after` 范围换回 `before` 内容；inverse 反之。
        let record = UndoRecord(
            target: Snapshot(range: edit.after, text: edit.beforeText, selection: beforeSelection),
            inverse: Snapshot(range: edit.before, text: afterText, selection: selectedRange)
        )
        undoManager.registerUndo(withTarget: self, selector: #selector(restore(_:)), object: record)
    }

    /// 撤销/重做共用：换回记录内容与当时选区，再把反向记录注册回去。
    @objc private func restore(_ record: UndoRecord) {
        apply(record.target)
        activeUndoManager?.registerUndo(
            withTarget: self,
            selector: #selector(restore(_:)),
            object: UndoRecord(target: record.inverse, inverse: record.target)
        )
        notifyChange()
        refreshToolbarState()
    }

    private func apply(_ snapshot: Snapshot) {
        session.replace(snapshot.range, with: snapshot.text)
        syncFromSession()
        let length = textStorage.length
        let location = min(snapshot.selection.location, length)
        selectedRange = NSRange(location: location, length: min(snapshot.selection.length, length - location))
    }

    private func clamp(_ range: NSRange) -> NSRange {
        let length = textStorage.length
        let location = min(max(range.location, 0), length)
        return NSRange(location: location, length: min(max(range.length, 0), length - location))
    }

    // MARK: - 外观

    private func applyTheme(previous: EditorTheme? = nil) {
        backgroundColor = theme.backgroundColor
        tintColor = theme.tintColor
        toolbar.selectionTintColor = theme.tintColor
        session.theme = theme
        if textStorage.length == 0 {
            typingAttributes[.foregroundColor] = theme.textColor
        } else if !isSyncing {
            reapplyThemeAttributes(previous: previous)
        }
        refreshToolbarState()
    }

    /// 换肤后重刷既有文本：文字颜色、字号与清单圆点都依赖主题。
    private func reapplyThemeAttributes(previous: EditorTheme?) {
        guard markedTextRange == nil, textStorage.length > 0 else { return }
        session.rebuildChecklistMarkers()
        // 用户自选的文字色不属于主题，只有当前色等于旧主题色（或根本没色）时才跟着换。
        let old = previous ?? theme
        session.text.enumerateAttribute(
            .foregroundColor,
            in: NSRange(location: 0, length: session.text.length),
            options: []
        ) { value, run, _ in
            let current = value as? UIColor
            let isThemeColor = current == nil
                || current?.isEqual(old.textColor) == true
                || current?.isEqual(old.secondaryTextColor) == true
            guard isThemeColor else { return }
            session.text.addAttribute(.foregroundColor, value: theme.textColor, range: run)
        }
        for paragraph in ParagraphEditing.paragraphRanges(in: session.text) {
            let style = session.style(at: paragraph.location)
            ParagraphEditing.applyFont(
                style.textStyle,
                to: session.text,
                range: paragraph,
                theme: theme,
                contentSizeCategory: traitCollection.preferredContentSizeCategory
            )
        }
        session.normalize()
        syncFromSession()
    }

    // MARK: - 图片布局

    /// 图片可占用的排版宽度：文本容器宽度减左右行内边距，与正文左右边缘对齐。
    var imageAvailableWidth: CGFloat {
        let contentWidth: CGFloat
        if textContainer.size.width > 0 {
            contentWidth = textContainer.size.width - textContainer.lineFragmentPadding * 2
        } else {
            contentWidth = bounds.width - textContainerInset.left - textContainerInset.right
        }
        guard contentWidth.isFinite, contentWidth > 0 else { return 1 }
        return contentWidth
    }

    /// 让所有图片跟随编辑区宽度铺满；首次布局、旋转、分屏与 Dynamic Type 都经过这里。
    /// 纯滚动不改变宽度，因此这里不会重复解码缩略图。
    private func updateImageAttachmentsForCurrentWidth(force: Bool = false) {
        guard textStorage.length > 0 else { return }
        let width = imageAvailableWidth
        guard force || abs(width - lastImageLayoutWidth) > 0.5 else { return }
        lastImageLayoutWidth = width
        var didChange = false
        var didRefreshThumbnail = false
        let scale = max(traitCollection.displayScale, 1)
        textStorage.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: textStorage.length),
            options: []
        ) { value, _, _ in
            guard let attachment = value as? ImageAttachment else { return }
            didChange = attachment.updateDisplayWidth(width) || didChange
            // 只有宽度真的变化、或首次布局时才可能重建缩略图。
            // 纯滚动不会改变宽度，因此这里不会反复解码。
            didRefreshThumbnail = attachment.refreshThumbnail(
                displayWidth: width,
                scale: scale
            ) || didRefreshThumbnail
        }
        guard didChange || didRefreshThumbnail,
              let layoutManager = textLayoutManager,
              let contents = layoutManager.textContentManager else { return }
        // 附件 bounds 是排版输入，TextKit 不会自动重新折行；整篇失效一次最稳妥。
        layoutManager.invalidateLayout(for: contents.documentRange)
    }

    override public func layoutSubviews() {
        super.layoutSubviews()
        updateImageAttachmentsForCurrentWidth()
    }

    // MARK: - 清单点击

    private func makeChecklistTapGesture() -> UITapGestureRecognizer {
        let gesture = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        gesture.cancelsTouchesInView = false
        // 必须限定接收范围：UITextView 靠 UITextInteraction 的手势放置光标，
        // 一个无条件接收的 tap 手势会在手势竞技场里赢过它，表现为"单击编辑区不放光标"。
        gesture.delegate = self
        return gesture
    }

    /// 只有触点落在清单圆点上时，自定义 tap 才参与竞争。
    ///
    /// iOS 27 会把文本视图内部的拖拽/滚动手势也交给这个代理；它们不是自定义 tap 时
    /// 必须放行，否则普通上下拖拽被拒绝，表现为编辑区无法滚动。
    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === checklistTapGesture else { return true }
        guard textStorage.length > 0 else { return false }
        let index = offset(from: beginningOfDocument, to: closestPosition(to: touch.location(in: self)) ?? beginningOfDocument)
        return [index, index - 1].contains { index in
            guard index >= 0, index < textStorage.length else { return false }
            return textStorage.attribute(.attachment, at: index, effectiveRange: nil) is ChecklistAttachment
        }
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard markedTextRange == nil, textStorage.length > 0 else { return }
        let point = gesture.location(in: self)
        guard let position = closestPosition(to: point) else { return }
        let index = offset(from: beginningOfDocument, to: position)
        let candidates = [index, index - 1].filter { $0 >= 0 && $0 < textStorage.length }
        guard candidates.contains(where: {
            textStorage.attribute(.attachment, at: $0, effectiveRange: nil) is ChecklistAttachment
        }) else { return }

        let paragraph = ParagraphEditing.paragraphRange(in: textStorage, at: index)
        let selection = selectedRange
        session.toggleChecklist(in: paragraph)
        syncFromSession()
        // R5.4：点圆点不移动光标，同步后把选区放回原处。
        selectedRange = NSRange(
            location: min(selection.location, textStorage.length),
            length: min(selection.length, max(textStorage.length - min(selection.location, textStorage.length), 0))
        )
        recordUndo(beforeSelection: selection)
        notifyChange()
        refreshToolbarState()
    }

    // MARK: - UITextViewDelegate

    public func textViewDidBeginEditing(_ textView: UITextView) {
        // 点回正文即收起格式面板，不让它挡着键盘。
        if formatPanel.viewController.presentingViewController != nil {
            formatPanel.dismiss()
        }
    }

    public func textViewDidChange(_ textView: UITextView) {
        guard !isSyncing else { return }
        syncSessionFromView()
        notifyChange()
        refreshToolbarState()
    }

    public func textViewDidChangeSelection(_ textView: UITextView) {
        guard !isSyncing else { return }
        updateTypingAttributes()
        refreshToolbarState()
    }

    /// 图片的单击查看走系统文本项主操作，不额外安装会抢占滚动/选区的 tap 手势。
    /// 默认菜单（复制、删除等）保持不变；只有图片附件的单击被接管。
    public func textView(
        _ textView: UITextView,
        primaryActionFor textItem: UITextItem,
        defaultAction: UIAction
    ) -> UIAction? {
        guard case .textAttachment(let attachment) = textItem.content,
              let imageAttachment = attachment as? ImageAttachment,
              onImageTap != nil else { return defaultAction }
        return UIAction { [weak self] _ in self?.handleImageTap(imageAttachment) }
    }

    /// 图片点击的可测执行路径：只解码原图并回调，不移动选区、不改文档。
    @discardableResult
    func handleImageTap(_ attachment: ImageAttachment) -> Bool {
        guard let image = attachment.decodedOriginalImage() else { return false }
        onImageTap?(image)
        return true
    }

    public func textView(
        _ textView: UITextView,
        shouldChangeTextIn range: NSRange,
        replacementText text: String
    ) -> Bool {
        guard text == "\n", markedTextRange == nil, !isSyncing else { return true }
        let caret = session.insertNewline(at: range)
        syncFromSession()
        selectedRange = NSRange(location: min(caret, textStorage.length), length: 0)
        recordUndo(beforeSelection: range)
        notifyChange()
        refreshToolbarState()
        return false
    }

    // MARK: - Dynamic Type

    private func handleContentSizeCategoryChange() {
        session.contentSizeCategory = traitCollection.preferredContentSizeCategory
        session.setDocument(textStorage.attributedSubstring(from: NSRange(location: 0, length: textStorage.length)))
        for paragraph in ParagraphEditing.paragraphRanges(in: session.text) {
            let style = session.style(at: paragraph.location)
            ParagraphEditing.applyFont(
                style.textStyle,
                to: session.text,
                range: paragraph,
                theme: theme,
                contentSizeCategory: traitCollection.preferredContentSizeCategory
            )
        }
        syncFromSession()
    }
}
