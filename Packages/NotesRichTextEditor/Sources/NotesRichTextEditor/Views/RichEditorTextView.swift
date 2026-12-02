import UIKit

/// 编辑区内核视图：承载 TextKit 2 排版、格式命令、工具条与图片附件交互。
@MainActor
public final class RichEditorTextView: UITextView, UITextViewDelegate {
    public var theme: EditorTheme {
        didSet { applyTheme() }
    }

    /// 内容变更回调（用户输入、格式命令、撤销都会触发）。
    public var onTextChange: ((NSAttributedString) -> Void)?
    /// 请求插入图片：由宿主决定来源（相册、相机等）。
    public var onInsertImageRequest: (() -> Void)?

    private let session: TextEditingSession
    private let toolbar = FormatToolbar()
    private var isSyncing = false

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
        backgroundColor = theme.backgroundColor
        textContainerInset = UIEdgeInsets(top: 16, left: 16, bottom: 24, right: 16)
        self.theme = theme
        applyTheme()
        addGestureRecognizer(makeChecklistTapGesture())
        accessibilityLabel = EditorStrings.editorLabel
        registerAttachmentViewProvider()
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
    }

    // MARK: - 命令

    public func perform(_ command: EditorCommand) {
        guard markedTextRange == nil else { return }
        let selection = selectedRange
        let snapshot = document
        let snapshotSelection = selection

        switch command {
        case .setTextStyle(let textStyle):
            session.setTextStyle(textStyle, in: selection)
        case .setList(let listKind):
            session.setList(listKind, in: selection)
        case .toggleEmphasis(let emphasis):
            session.toggleEmphasis(emphasis, in: selection)
        case .indent(let delta):
            session.indent(delta: delta, in: selection)
        case .insertImage:
            onInsertImageRequest?()
            return
        case .undo:
            undoManager?.undo()
            syncSessionFromView()
            refreshToolbarState()
            return
        case .redo:
            undoManager?.redo()
            syncSessionFromView()
            refreshToolbarState()
            return
        }

        syncFromSession()
        registerUndo(snapshot: snapshot, selection: snapshotSelection)
        notifyChange()
        refreshToolbarState()
    }

    /// 插入图片（独占一段），宿主拿到图片后调用。
    public func insertImage(_ image: UIImage) {
        guard markedTextRange == nil else { return }
        let snapshot = document
        let caret = session.insertImage(image, at: selectedRange, maxWidth: bounds.width - textContainerInset.left - textContainerInset.right)
        syncFromSession()
        selectedRange = NSRange(location: min(caret, textStorage.length), length: 0)
        registerUndo(snapshot: snapshot, selection: selectedRange)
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
        for emphasis in ParagraphEditing.Emphasis.allCases where session.hasEmphasis(emphasis, in: selection) {
            state.emphases.insert(emphasis)
        }
        state.canUndo = undoManager?.canUndo ?? false
        state.canRedo = undoManager?.canRedo ?? false
        toolbar.update(state: state)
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
        refreshImageSelection()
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
        }
        typingAttributes = attributes
    }

    private func registerUndo(snapshot: NSAttributedString, selection: NSRange) {
        undoManager?.registerUndo(withTarget: self, selector: #selector(restore(_:)), object: snapshot)
    }

    /// 撤销/重做共用：恢复快照，并把当前内容注册为反向操作。
    @objc private func restore(_ snapshot: NSAttributedString) {
        let current = document
        setDocument(snapshot)
        undoManager?.registerUndo(withTarget: self, selector: #selector(restore(_:)), object: current)
        notifyChange()
        refreshToolbarState()
    }

    // MARK: - 外观

    private func applyTheme() {
        backgroundColor = theme.backgroundColor
        tintColor = theme.tintColor
        if textStorage.length == 0 {
            typingAttributes[.foregroundColor] = theme.textColor
        }
        refreshToolbarState()
    }

    private func registerAttachmentViewProvider() {
        NSTextAttachment.registerViewProviderClass(ImageAttachmentViewProvider.self, forFileType: "public.png")
    }

    private func refreshImageSelection() {
        for case let imageView as ResizableImageView in subviews {
            imageView.refreshSelectionState()
        }
    }

    // MARK: - 清单点击

    private func makeChecklistTapGesture() -> UITapGestureRecognizer {
        let gesture = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        gesture.cancelsTouchesInView = false
        return gesture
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
        let snapshot = document
        session.toggleChecklist(in: paragraph)
        syncFromSession()
        registerUndo(snapshot: snapshot, selection: selectedRange)
        notifyChange()
        refreshToolbarState()
    }

    // MARK: - UITextViewDelegate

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
        refreshImageSelection()
    }

    public func textView(
        _ textView: UITextView,
        shouldChangeTextIn range: NSRange,
        replacementText text: String
    ) -> Bool {
        guard text == "\n", markedTextRange == nil, !isSyncing else { return true }
        let snapshot = document
        let caret = session.insertNewline(at: range)
        syncFromSession()
        selectedRange = NSRange(location: min(caret, textStorage.length), length: 0)
        registerUndo(snapshot: snapshot, selection: range)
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
