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
    /// 用户点击正文图片时回调压缩原图内容，由宿主决定何时、在哪个线程解码。
    public var onImageTap: ((ImageAttachmentContent) -> Void)?

    private let session: TextEditingSession
    private let toolbar = FormatToolbar()
    private let imageOverlayContainer = UIView()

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
    private var lastImageLayoutWidth: CGFloat = 0
    private struct PendingImagePresentation {
        var contentIDs: Set<UUID> = []
        var scrollTargetID: UUID?
    }
    private var pendingImagePresentation = PendingImagePresentation()
    private var isImagePresentationScheduled = false
    private var needsImageReconciliation = false
    private var isImageReconciliationScheduled = false
    private var needsImagePrune = false
    private var imageVerificationWorkItem: DispatchWorkItem?

    /// 无窗口的视图不会创建撤销管理器；单测与宿主可经此注入。
    var undoManagerOverride: UndoManager?

    private var activeUndoManager: UndoManager? { undoManagerOverride ?? undoManager }

    /// 清单圆点点击手势。保存引用，供代理区分它与文本视图自身的滚动手势。
    private lazy var checklistTapGesture = makeChecklistTapGesture()

    public init(theme: EditorTheme = .notes) {
        self.theme = theme
        self.session = TextEditingSession(theme: theme)
        // 不要用 `super.init(usingTextLayoutManager:)`：Swift 把它当成实例初始化器，
        // 实际是类工厂方法 `+textViewUsingTextLayoutManager:`，运行时会 unrecognized selector。
        // iOS 16 起 UITextView 默认就是 TextKit 2，只要不访问 `.layoutManager` 就不会回落。
        super.init(frame: .zero, textContainer: nil)
        imageOverlayContainer.backgroundColor = .clear
        imageOverlayContainer.isUserInteractionEnabled = false
        addSubview(imageOverlayContainer)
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
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(textStorageDidProcessEditing(_:)),
            name: NSTextStorage.didProcessEditingNotification,
            object: textStorage
        )
        refreshToolbarState()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let imageOverlaySize = imageOverlayContainer.bounds.size
        if imageOverlaySize != contentSize {
            imageOverlayContainer.frame = CGRect(origin: .zero, size: contentSize)
            bringSubviewToFront(imageOverlayContainer)
        }
        if bounds.width != lastImageLayoutWidth {
            lastImageLayoutWidth = bounds.width
            let fullRange = NSRange(location: 0, length: textStorage.length)
            textStorage.enumerateAttribute(.attachment, in: fullRange, options: []) { value, _, _ in
                (value as? ImageAttachment)?.bind(to: self, displayWidth: imageAvailableWidth)
            }
            scheduleImageReconciliation()
        }
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        if !pendingImagePresentation.contentIDs.isEmpty {
            scheduleImagePresentation()
        }
        scheduleImageReconciliation()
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
        syncFromSession(applyingRecentEdit: true, scrollNewImagesIntoView: true)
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

    private func syncFromSession(
        applyingRecentEdit: Bool = false,
        scrollNewImagesIntoView: Bool = false
    ) {
        guard !isSyncing, markedTextRange == nil else { return }
        isSyncing = true
        let selection = selectedRange
        let previousImageIDs = imageAttachmentIDs()
        if !applyingRecentEdit || !applyRecentSessionEdit() {
            textStorage.setAttributedString(session.text)
        }
        selectedRange = NSRange(
            location: min(selection.location, textStorage.length),
            length: min(selection.length, max(textStorage.length - min(selection.location, textStorage.length), 0))
        )
        isSyncing = false
        bindImageAttachments()
        pruneImageOverlays()
        needsImagePrune = false
        scheduleImageReconciliation()
        updateTypingAttributes()
        let insertedImages = imageAttachments().filter {
            !previousImageIDs.contains($0.content.id)
        }
        if !insertedImages.isEmpty {
            scheduleImagePresentation(
                for: insertedImages,
                scrollIntoView: scrollNewImagesIntoView
            )
        }
    }

    /// 命令只改了一个局部范围时，把真实编辑事件交给 TextKit，而不是整段替换文本。
    /// 整段替换会让 TextKit 保留旧的渲染表面，附件 provider 要等滚动才重新挂载。
    private func applyRecentSessionEdit() -> Bool {
        guard let edit = session.lastEdit,
              NSMaxRange(edit.before) <= textStorage.length,
              NSMaxRange(edit.after) <= session.text.length else {
            return false
        }
        let current = textStorage.attributedSubstring(from: edit.before)
        guard current.isEqual(to: edit.beforeText) else { return false }
        textStorage.replaceCharacters(
            in: edit.before,
            with: session.text.attributedSubstring(from: edit.after)
        )
        return true
    }

    private func bindImageAttachments() {
        let fullRange = NSRange(location: 0, length: textStorage.length)
        textStorage.enumerateAttribute(.attachment, in: fullRange, options: []) { value, _, _ in
            (value as? ImageAttachment)?.bind(to: self, displayWidth: imageAvailableWidth)
        }
    }

    /// 删除、撤销或整篇替换后，TextKit 不保证立即销毁已经手动挂到画布上的
    /// 图片层；按附件身份回收，避免旧图残留在新内容上方。
    private func pruneImageOverlays() {
        let liveIDs = imageAttachmentIDs()
        ImageAttachmentDisplayRegistry.shared.prune(keeping: liveIDs)
    }

    private func imageAttachmentIDs() -> Set<UUID> {
        Set(imageAttachments().map(\.content.id))
    }

    private func syncSessionFromView() {
        guard !isSyncing else { return }
        isSyncing = true
        session.setDocumentWithoutNormalizing(textStorage.attributedSubstring(from: NSRange(location: 0, length: textStorage.length)))
        isSyncing = false
    }

    /// 覆盖 UITextView、输入法候选、粘贴与程序化编辑。附件模型不会因此改变，
    /// 但 TextKit 可能先卸载 provider view；统一交给下一轮可见附件对账恢复。
    @objc private func textStorageDidProcessEditing(_ notification: Notification) {
        if textStorage.changeInLength < 0 {
            needsImagePrune = true
        }
        scheduleImageReconciliation()
        // 没有窗口时不会进入渲染提交周期，删除必须立即回收旧图层；
        // 有窗口时交给合并后的可见范围对账，避免连续退格反复扫描全篇。
        if window == nil {
            pruneImagesIfNeeded()
        }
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

    /// TextKit 2 只在 viewport 被布局时为附件创建 view provider。整段替换文本后，
    /// 插入段落可能还没有进入 viewport，表现为图片要等用户滚动才出现。
    /// 这里只对新增图片所在段落做一次局部布局，并在下一个主线程循环强制布局 viewport。
    private func scheduleImagePresentation(
        for attachments: [ImageAttachment],
        scrollIntoView: Bool
    ) {
        let ids = Set(attachments.map(\.content.id))
        guard !ids.isEmpty else { return }
        pendingImagePresentation.contentIDs.formUnion(ids)
        if scrollIntoView, pendingImagePresentation.scrollTargetID == nil {
            pendingImagePresentation.scrollTargetID = attachments.first?.content.id
        }
        scheduleImagePresentation()
    }

    private func scheduleImagePresentation() {
        guard !isImagePresentationScheduled else { return }
        isImagePresentationScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isImagePresentationScheduled = false
            // 还没有窗口时保留 pending，等 didMoveToWindow 再呈现。
            guard self.window != nil else { return }
            self.presentPendingImages()
        }
    }

    /// 编辑类事件常发生在 TextKit 完成下一次渲染提交之前。先合并到下一轮主线程，
    /// 再在短延迟后确认一次，避免 provider 被 UIKit 延后卸载后又留下空白。
    private func scheduleImageReconciliation() {
        needsImageReconciliation = true

        imageVerificationWorkItem?.cancel()
        let verification = DispatchWorkItem { [weak self] in
            guard let self, self.window != nil else { return }
            self.needsImageReconciliation = false
            self.reconcileVisibleImageViews()
        }
        imageVerificationWorkItem = verification
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: verification)

        guard !isImageReconciliationScheduled else { return }
        isImageReconciliationScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isImageReconciliationScheduled = false
            guard self.window != nil, self.needsImageReconciliation else { return }
            self.needsImageReconciliation = false
            self.reconcileVisibleImageViews()
        }
    }

    /// 只对 TextKit 当前 viewport 中的图片做幂等修复，成本与可见图片数量相关，
    /// 不遍历整篇文档，也不重新生成缩略图或解码原图。
    private func reconcileVisibleImageViews() {
        guard textStorage.length > 0, let layoutManager = textLayoutManager else {
            pruneImagesIfNeeded()
            return
        }
        layoutManager.textViewportLayoutController.layoutViewport()
        guard let viewportRange = layoutManager.textViewportLayoutController.viewportRange else {
            pruneImagesIfNeeded()
            return
        }

        let documentStart = layoutManager.documentRange.location
        let viewportStart = layoutManager.offset(from: documentStart, to: viewportRange.location)
        let viewportEnd = layoutManager.offset(from: documentStart, to: viewportRange.endLocation)
        let lower = max(min(viewportStart, viewportEnd) - 1, 0)
        let upper = min(max(viewportStart, viewportEnd) + 1, textStorage.length)
        guard upper > lower else {
            pruneImagesIfNeeded()
            return
        }

        textStorage.enumerateAttribute(
            .attachment,
            in: NSRange(location: lower, length: upper - lower),
            options: []
        ) { value, range, _ in
            guard let attachment = value as? ImageAttachment else { return }
            repairImagePresentation(attachment, range: range, layoutManager: layoutManager)
        }
        pruneImagesIfNeeded()
    }

    private func pruneImagesIfNeeded() {
        guard needsImagePrune else { return }
        needsImagePrune = false
        pruneImageOverlays()
    }

    private func presentPendingImages() {
        guard !pendingImagePresentation.contentIDs.isEmpty else { return }
        let contentIDs = pendingImagePresentation.contentIDs
        let scrollTargetID = pendingImagePresentation.scrollTargetID
        pendingImagePresentation = PendingImagePresentation()
        presentImages(contentIDs: contentIDs, scrollTargetID: scrollTargetID)

        // UITextView 在完成本次编辑后的下一个渲染 pass 才会重新配置附件 view。
        // 首次强制布局若发生在它内部 commit 之前，会只挂上部分 provider。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.presentImages(contentIDs: contentIDs, scrollTargetID: scrollTargetID)
        }
    }

    private func presentImages(contentIDs: Set<UUID>, scrollTargetID: UUID?) {
        let rangesByID = imageRanges(containing: contentIDs)
        guard !rangesByID.isEmpty, let layoutManager = textLayoutManager else { return }

        // 只保证新增图片段落完成布局，不遍历或失效整篇文档。
        for range in rangesByID.values {
            let paragraph = ParagraphEditing.paragraphRange(in: textStorage, at: range.location)
            if let textRange = textRange(for: paragraph, in: layoutManager) {
                layoutManager.invalidateLayout(for: textRange)
                layoutManager.ensureLayout(for: textRange)
            }
        }
        setNeedsLayout()
        layoutIfNeeded()
        layoutManager.textViewportLayoutController.layoutViewport()
        mountImageViewsMissingFromTextKit(rangesByID, layoutManager: layoutManager)

        guard let scrollTargetID, let targetRange = rangesByID[scrollTargetID] else { return }
        scrollImageIntoView(targetRange, layoutManager: layoutManager)
        layoutIfNeeded()
        layoutManager.textViewportLayoutController.layoutViewport()
        mountImageViewsMissingFromTextKit(rangesByID, layoutManager: layoutManager)
    }

    /// UITextView 的 `scrollRangeToVisible` 在刚提交附件排版时可能不移动视口。
    /// 直接按 fragment 的内容坐标调整 offset，避免自动呈现依赖 UIKit 尚未提交的状态。
    private func scrollImageIntoView(
        _ range: NSRange,
        layoutManager: NSTextLayoutManager
    ) {
        let documentStart = layoutManager.documentRange.location
        guard let location = layoutManager.location(documentStart, offsetBy: range.location),
              let fragment = layoutManager.textLayoutFragment(for: location) else {
            return
        }
        let targetFrame = fragment.layoutFragmentFrame.offsetBy(
            dx: textContainerInset.left,
            dy: textContainerInset.top
        )
        let viewport = CGRect(
            x: contentOffset.x,
            y: contentOffset.y + adjustedContentInset.top,
            width: bounds.width,
            height: max(bounds.height - adjustedContentInset.top - adjustedContentInset.bottom, 1)
        )
        guard !viewport.intersects(targetFrame) else { return }

        let minimumOffset = -adjustedContentInset.top
        let maximumOffset = max(
            contentSize.height + adjustedContentInset.bottom - bounds.height,
            minimumOffset
        )
        let targetOffset = targetFrame.minY - adjustedContentInset.top
        setContentOffset(
            CGPoint(
                x: contentOffset.x,
                y: min(max(targetOffset, minimumOffset), maximumOffset)
            ),
            animated: false
        )
    }

    /// UIKit 偶发只把同一批新增附件中的第一个 view 挂到 TextKit fragment。
    /// provider 已挂载时完全交给 TextKit；只有 `superview == nil` 的视图才补到
    /// 内容覆盖层，避免空白，同时保持 CALayer 滚动合成与旋转后的几何一致。
    private func mountImageViewsMissingFromTextKit(
        _ rangesByID: [UUID: NSRange],
        layoutManager: NSTextLayoutManager
    ) {
        let contentIDs = Set(rangesByID.keys)
        let attachmentsByID = Dictionary(
            uniqueKeysWithValues: imageAttachments()
                .filter { contentIDs.contains($0.content.id) }
                .map { ($0.content.id, $0) }
        )
        guard !attachmentsByID.isEmpty else { return }

        for (contentID, attachment) in attachmentsByID {
            guard let range = rangesByID[contentID] else { continue }
            repairImagePresentation(attachment, range: range, layoutManager: layoutManager)
        }
    }

    /// 单个图片附件的幂等修复。TextKit 正常托管的 view 不移动；provider 视图
    /// 丢失、未加载或未挂载时才创建并按 fragment 几何补到兜底层。
    private func repairImagePresentation(
        _ attachment: ImageAttachment,
        range: NSRange,
        layoutManager: NSTextLayoutManager
    ) {
        let documentStart = layoutManager.documentRange.location
        guard let location = layoutManager.location(documentStart, offsetBy: range.location) else {
            return
        }
        var fragment = layoutManager.textLayoutFragment(for: location)
        if fragment == nil {
            let paragraph = ParagraphEditing.paragraphRange(in: textStorage, at: range.location)
            if let paragraphRange = textRange(for: paragraph, in: layoutManager) {
                layoutManager.ensureLayout(for: paragraphRange)
                fragment = layoutManager.textLayoutFragment(for: location)
            }
        }
        guard let fragment else { return }

        let provider = fragment.textAttachmentViewProviders.first(where: {
            ($0.textAttachment as? ImageAttachment)?.content.id == attachment.content.id
        }) ?? attachment.viewProvider(
            for: self,
            location: location,
            textContainer: textContainer
        )
        guard let provider else { return }
        if provider.view == nil {
            provider.loadView()
        }
        guard let imageView = provider.view as? ImageAttachmentView else { return }

        let displayBounds = attachment.displayBounds(fittingWidth: imageAvailableWidth)
        let overlayFrame = CGRect(
            x: fragment.layoutFragmentFrame.minX + textContainerInset.left,
            y: fragment.layoutFragmentFrame.minY + textContainerInset.top,
            width: displayBounds.width,
            height: displayBounds.height
        )
        if imageView.superview == nil {
            imageView.frame = overlayFrame
            bringSubviewToFront(imageOverlayContainer)
            imageOverlayContainer.addSubview(imageView)
        } else if imageView.superview === imageOverlayContainer {
            imageView.frame = overlayFrame
        }
        imageView.prepareForPresentation()
    }

    private func imageAttachments() -> [ImageAttachment] {
        guard textStorage.length > 0 else { return [] }
        var result: [ImageAttachment] = []
        textStorage.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: textStorage.length),
            options: []
        ) { value, _, _ in
            guard let attachment = value as? ImageAttachment else { return }
            result.append(attachment)
        }
        return result
    }

    private func imageRanges(containing contentIDs: Set<UUID>) -> [UUID: NSRange] {
        guard textStorage.length > 0 else { return [:] }
        var result: [UUID: NSRange] = [:]
        textStorage.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: textStorage.length),
            options: []
        ) { value, range, _ in
            guard let attachment = value as? ImageAttachment,
                  contentIDs.contains(attachment.content.id) else { return }
            result[attachment.content.id] = range
        }
        return result
    }

    private func textRange(
        for range: NSRange,
        in layoutManager: NSTextLayoutManager
    ) -> NSTextRange? {
        let documentStart = layoutManager.documentRange.location
        guard let start = layoutManager.location(documentStart, offsetBy: range.location),
              let end = layoutManager.location(documentStart, offsetBy: NSMaxRange(range)) else {
            return nil
        }
        return NSTextRange(location: start, end: end)
    }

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
        scheduleImageReconciliation()
        notifyChange()
        refreshToolbarState()
    }

    public func textViewDidChangeSelection(_ textView: UITextView) {
        guard !isSyncing else { return }
        updateTypingAttributes()
        refreshToolbarState()
    }

    // MARK: - UIScrollViewDelegate

    /// 滚动会把新的 fragment 带进视口。TextKit 偶尔没有为该 fragment 安装
    /// provider view，表现为“高度还在但图片空白”。只在拖拽/减速结束后对账
    /// 可见范围，避免滚动每一帧都触发布局。
    public func scrollViewDidEndDragging(
        _ scrollView: UIScrollView,
        willDecelerate decelerate: Bool
    ) {
        if !decelerate {
            scheduleImageReconciliation()
        }
    }

    public func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        scheduleImageReconciliation()
    }

    public func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        scheduleImageReconciliation()
    }

    /// 程序化设置 offset 时不会走拖拽结束回调；非用户滚动只合并一次。
    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !scrollView.isTracking, !scrollView.isDecelerating else { return }
        scheduleImageReconciliation()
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

    /// 图片点击的可测执行路径：只把原图内容交给宿主，不移动选区、不改文档。
    @discardableResult
    func handleImageTap(_ attachment: ImageAttachment) -> Bool {
        guard onImageTap != nil else { return false }
        onImageTap?(attachment.content)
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
