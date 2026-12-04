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

    /// 图片缩放浮层：图片本身由 TextKit 原生绘制，这里只画四个角点手柄。
    private let imageOverlay = ImageResizeOverlay()

    /// 测试用：手柄是否可见。
    var imageOverlayVisibleForTesting: Bool { !imageOverlay.isHidden }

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
        self.theme = theme
        applyTheme()
        addGestureRecognizer(makeChecklistTapGesture())
        imageOverlay.onWidthChange = { [weak self] width in self?.applyImageWidth(width) }
        imageOverlay.onWidthCommit = { [weak self] from, to in self?.commitImageWidth(from: from, to: to) }
        addSubview(imageOverlay)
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
        guard markedTextRange == nil else { return }
        let selection = selectedRange
        let caret = session.insertImage(
            image,
            at: selection,
            maxWidth: bounds.width - textContainerInset.left - textContainerInset.right
        )
        syncFromSession()
        selectedRange = NSRange(location: min(caret, textStorage.length), length: 0)
        updateImageOverlay()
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
        updateImageOverlay()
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

    // MARK: - 图片缩放

    /// 当前选区（含零长光标）落在哪个图片附件上。
    private func selectedImageAttachment() -> ImageAttachment? {
        let selection = selectedRange
        guard textStorage.length > 0 else { return nil }
        let probe = selection.length > 0
            ? selection
            : NSRange(location: min(selection.location, textStorage.length - 1), length: 1)
        let clamped = NSIntersectionRange(probe, NSRange(location: 0, length: textStorage.length))
        guard clamped.length > 0 else { return nil }
        return textStorage.attribute(.attachment, at: clamped.location, effectiveRange: nil) as? ImageAttachment
    }

    /// 手柄只在图片字符被选中（或光标停在图片上）时出现，位置取 TextKit 2 的排版片段。
    private func updateImageOverlay() {
        guard let attachment = selectedImageAttachment(),
              let rect = attachmentRect(attachment),
              rect.width > 0, rect.height > 0 else {
            imageOverlay.isHidden = true
            return
        }
        imageOverlay.frame = rect
        imageOverlay.isHidden = false
        imageOverlay.setNeedsLayout()
    }

    /// 附件所在排版片段在 text view 坐标里的位置（片段坐标以 text container 原点为准）。
    private func attachmentRect(_ attachment: ImageAttachment) -> CGRect? {
        guard let layoutManager = textLayoutManager,
              let range = ImageSelection.range(of: attachment, in: textStorage),
              let location = layoutManager.location(layoutManager.documentRange.location, offsetBy: range.location),
              let fragment = layoutManager.textLayoutFragment(for: location) else { return nil }
        return fragment.layoutFragmentFrame.offsetBy(dx: textContainerInset.left, dy: textContainerInset.top)
    }

    private func applyImageWidth(_ width: CGFloat) {
        guard let attachment = selectedImageAttachment() else { return }
        let ratio = max(attachment.bitmap.size.height, 1) / max(attachment.bitmap.size.width, 1)
        attachment.bounds = CGRect(x: 0, y: 0, width: width, height: width * ratio)
        invalidateLayoutForWholeDocument()
        updateImageOverlay()
    }

    /// 拖拽结束才登记撤销，中间过程不入栈。
    private func commitImageWidth(from: CGFloat, to: CGFloat) {
        guard let undoManager = activeUndoManager else { return }
        undoManager.registerUndo(withTarget: self, selector: #selector(restoreImageWidth(_:)), object: NSNumber(value: Double(from)))
        _ = to
    }

    @objc private func restoreImageWidth(_ width: NSNumber) {
        let current = selectedImageAttachment()?.bounds.width ?? 0
        applyImageWidth(CGFloat(truncating: width))
        activeUndoManager?.registerUndo(withTarget: self, selector: #selector(restoreImageWidth(_:)), object: NSNumber(value: Double(current)))
        notifyChange()
    }

    private func invalidateLayoutForWholeDocument() {
        guard let layoutManager = textLayoutManager, let contents = layoutManager.textContentManager else { return }
        layoutManager.invalidateLayout(for: contents.documentRange)
    }

    override public func layoutSubviews() {
        super.layoutSubviews()
        updateImageOverlay()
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
    public func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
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
        updateImageOverlay()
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
        updateImageOverlay()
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
