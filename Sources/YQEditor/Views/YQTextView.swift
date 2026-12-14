import UIKit

/// UIKit 富文本编辑器视图：继承 `UIView`，内部封装私有 TextKit 2 `UITextView`。
///
/// 采用组合替代继承的设计：
/// - 底层 `UITextView` 的 `delegate`、`textStorage`、`inputAccessoryView` 与 TextKit 2 排版栈由 SDK 独占，
///   彻底避免外部覆盖代理、误改 `attributedText` 或访问 `.layoutManager` 降级到 TextKit 1；
/// - 与 `YQEditorSession` 共享 `textStorage` 作为唯一数据源（Single Source of Truth），
///   所有命令与撤销均在原地做局部更新，避免全量拷贝与整篇重排；
/// - 对外提供强类型 `YQTextViewDelegate` 协议、轻量闭包回调，以及高频安全的焦点/选区/边距/滚动转发接口。
@MainActor
public final class YQTextView: UIView {
    // MARK: - 外观与本地化配置

    public var theme: YQEditorTheme {
        didSet { applyTheme(previous: oldValue) }
    }

    /// 编辑器 UI 与无障碍文案；支持运行时动态切换语言或自定义覆盖。
    public var localization: YQEditorLocalization {
        didSet {
            guard localization != oldValue else { return }
            applyLocalization()
        }
    }

    /// 工具条上摆哪些按钮，默认全摆。宿主可只挑一部分（顺序即显示顺序）；
    /// 传空数组时自动隐藏键盘上方工具条，恢复非空时自动重新挂载。
    public var toolbarItems: [YQEditorToolbarItem] = YQEditorToolbarItem.allCases {
        didSet {
            toolbar.setItems(toolbarItems)
            let desiredAccessory = desiredInputAccessoryView
            if backingTextView.inputAccessoryView !== desiredAccessory {
                backingTextView.inputAccessoryView = desiredAccessory
                backingTextView.reloadInputViews()
            }
            refreshToolbarState()
        }
    }

    // MARK: - 代理与闭包回调

    /// 强类型事件代理：可与下方轻量闭包并存使用。
    public weak var delegate: (any YQTextViewDelegate)?

    /// 内容变更回调（用户输入、格式命令、撤销、清单勾选、插图都会触发）。
    public var onTextChange: ((NSAttributedString) -> Void)?
    /// 请求插入图片：由宿主决定来源（相册、相机等）。
    public var onInsertImageRequest: (() -> Void)?
    /// 用户点击正文图片时回调原图数据源句柄，由宿主决定何时、在哪个线程解码。
    public var onImageTap: ((YQImageContent) -> Void)?
    /// 选区与工具条状态快照变更回调（供 `YQEditorController` 或宿主导航栏联动）。
    public var onStateChange: ((YQEditorState) -> Void)?
    /// 编辑区聚焦态变化回调。
    public var onFocusChange: ((Bool) -> Void)?

    /// 当前最新的选区与工具条状态快照。
    public private(set) var currentState = YQEditorState()

    // MARK: - 安全透传的编辑、选区、边距与滚动属性

    public var isEditable: Bool {
        get { backingTextView.isEditable }
        set { backingTextView.isEditable = newValue }
    }

    public var isSelectable: Bool {
        get { backingTextView.isSelectable }
        set { backingTextView.isSelectable = newValue }
    }

    public var selectedRange: NSRange {
        get { backingTextView.selectedRange }
        set { backingTextView.selectedRange = clamp(newValue) }
    }

    public var textContainerInset: UIEdgeInsets {
        get { backingTextView.textContainerInset }
        set { backingTextView.textContainerInset = newValue }
    }

    public var contentInset: UIEdgeInsets {
        get { backingTextView.contentInset }
        set {
            baseContentInset = newValue
            applyEffectiveContentInsets()
        }
    }

    public var contentOffset: CGPoint {
        get { backingTextView.contentOffset }
        set { backingTextView.contentOffset = newValue }
    }

    public var contentSize: CGSize {
        backingTextView.contentSize
    }

    public var keyboardDismissMode: UIScrollView.KeyboardDismissMode {
        get { backingTextView.keyboardDismissMode }
        set { backingTextView.keyboardDismissMode = newValue }
    }

    public var showsVerticalScrollIndicator: Bool {
        get { backingTextView.showsVerticalScrollIndicator }
        set { backingTextView.showsVerticalScrollIndicator = newValue }
    }

    public var alwaysBounceVertical: Bool {
        get { backingTextView.alwaysBounceVertical }
        set { backingTextView.alwaysBounceVertical = newValue }
    }

    public func setContentOffset(_ contentOffset: CGPoint, animated: Bool) {
        backingTextView.setContentOffset(contentOffset, animated: animated)
    }

    public func scrollRangeToVisible(_ range: NSRange) {
        backingTextView.scrollRangeToVisible(clamp(range))
    }

    // MARK: - 焦点与撤销响应者转发

    override public var canBecomeFirstResponder: Bool {
        backingTextView.canBecomeFirstResponder
    }

    override public var isFirstResponder: Bool {
        backingTextView.isFirstResponder
    }

    @discardableResult
    override public func becomeFirstResponder() -> Bool {
        backingTextView.becomeFirstResponder()
    }

    @discardableResult
    override public func resignFirstResponder() -> Bool {
        backingTextView.resignFirstResponder()
    }

    override public var undoManager: UndoManager? {
        backingTextView.undoManager ?? super.undoManager
    }

    // MARK: - 内部成员（模块内与单测可见，对外严格隐藏）

    /// 私有底层 `UITextView`：iOS 16+ 默认启用 TextKit 2，严禁对外暴露或访问 `.layoutManager`。
    private let backingTextView = BackingTextView(frame: .zero, textContainer: nil)
    /// 仅供模块内单测驱动真实 `UITextView` 路径（如 `insertText`、`setMarkedText`、`textView.delegate`）。
    var textView: UITextView {
        backingTextView
    }

    var textStorage: NSTextStorage {
        backingTextView.textStorage
    }

    /// 私有内部代理：直接赋值给 `backingTextView.delegate`，永不被外部覆盖。
    private let internalDelegate = InternalTextViewDelegate()
    private let gestureDelegateProxy = ChecklistGestureDelegateProxy()

    /// 直接绑定 `backingTextView.textStorage` 的编辑内核，零双份拷贝。
    private lazy var session = YQEditorSession(
        storage: backingTextView.textStorage,
        theme: theme,
        contentSizeCategory: traitCollection.preferredContentSizeCategory
    )
    /// 仅供模块内单测校验单一数据源不变量。
    var editingSession: YQEditorSession {
        session
    }

    /// 实例级图片视图注册表：按编辑器隔离，彻底避免多编辑器实例间互相回收图片视图。
    let imageDisplayRegistry = ImageAttachmentDisplayRegistry()

    let toolbar: FormatToolbar
    private let imageOverlayContainer = UIView()

    /// 系统格式面板：按需创建并在换肤/系统字号变化后失效重建，确保配色与预览字体始终同步。
    private var cachedFormatPanel: TextFormattingPanel?
    /// 零高空输入视图：弹出格式面板期间替代系统键盘，既收起软键盘又保持 `isFirstResponder == true` 与光标可见。
    private let keyboardSuppressionInputView = UIView(frame: .zero)
    private var isFormatPanelPresented = false
    /// 宿主配置的基础 `contentInset`（不含格式面板临时增加的底部避让高度）。
    private var baseContentInset = UIEdgeInsets(top: 0, left: 0, bottom: 24, right: 0)
    /// 格式面板打开期间附加的底部避让高度，保证文末内容可滚到面板上方且不遮挡光标。
    private var formatPanelBottomInset: CGFloat = 0

    /// 仅供模块内单测验证换肤后格式面板已同步更新。
    var activeFormatPanelTintColor: UIColor? {
        cachedFormatPanel?.viewController.view.tintColor
    }

    /// 仅供模块内单测断言格式面板当前是否处于呈现态。
    var isFormatPanelActive: Bool {
        isFormatPanelPresented
    }

    private var desiredInputAccessoryView: UIView? {
        guard !isFormatPanelPresented, !toolbar.displayedItems.isEmpty else { return nil }
        return toolbar
    }

    /// 中文 IME 组词开始前捕获的属性上下文，用于在候选词提交后补齐被 UIKit 剥离的段落样式与空段首字字体。
    private struct PreCompositionContext {
        let startLocation: Int
        let attributes: [NSAttributedString.Key: Any]
    }

    /// 最近一次由 SDK 解析完成的 `typingAttributes`，避免 UIKit 在 IME 期间改写后丢掉原始样式。
    private var lastResolvedTypingAttributes: [NSAttributedString.Key: Any] = [:]
    private var preCompositionContext: PreCompositionContext?
    /// 用户在零选区空行手动切换行内格式（如取消标题加粗/斜体/改色）时记录光标位置，
    /// 防止格式面板收起触发同位置 `didChangeSelection` 时把预设重置回默认字重。
    private var pendingTypingOverrideLocation: Int?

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

    private var activeUndoManager: UndoManager? {
        undoManagerOverride ?? backingTextView.undoManager ?? super.undoManager
    }

    /// 清单圆点点击手势。保存引用，供代理区分它与文本视图自身的滚动手势。
    private lazy var checklistTapGesture = makeChecklistTapGesture()

    // MARK: - 初始化与生命周期

    public init(
        theme: YQEditorTheme = .notes,
        localization: YQEditorLocalization = .system
    ) {
        self.theme = theme
        self.localization = localization
        toolbar = FormatToolbar(localization: localization)
        super.init(frame: .zero)

        internalDelegate.owner = self
        gestureDelegateProxy.owner = self

        backingTextView.frame = bounds
        backingTextView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backingTextView.delegate = internalDelegate
        backingTextView.inputAccessoryView = toolbar
        backingTextView.textContainerInset = UIEdgeInsets(top: 16, left: 16, bottom: 24, right: 16)
        // 只设 textContainerInset 不会扩大可滚动范围，最后一行会被键盘上的工具条压住。
        // 同步补齐基础 contentInset.bottom，给文末留出可上滚的余量。
        baseContentInset.bottom = backingTextView.textContainerInset.bottom
        applyEffectiveContentInsets()
        backingTextView.onLayout = { [weak self] in
            self?.handleBackingTextViewLayout()
        }
        addSubview(backingTextView)

        imageOverlayContainer.backgroundColor = .clear
        imageOverlayContainer.isUserInteractionEnabled = false
        backingTextView.addSubview(imageOverlayContainer)

        toolbar.onCommand = { [weak self] command in self?.perform(command) }
        toolbar.onShowFormatPanel = { [weak self] in self?.presentFormatPanel() }

        backgroundColor = theme.backgroundColor
        backingTextView.backgroundColor = theme.backgroundColor
        applyTheme()
        backingTextView.addGestureRecognizer(checklistTapGesture)
        accessibilityLabel = localization.editorLabel
        backingTextView.accessibilityLabel = localization.editorLabel

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: YQTextView, _) in
            view.handleContentSizeCategoryChange()
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(textStorageDidProcessEditing(_:)),
            name: NSTextStorage.didProcessEditingNotification,
            object: backingTextView.textStorage
        )
        updateTypingAttributes()
        refreshToolbarState()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override public func layoutSubviews() {
        super.layoutSubviews()
        if backingTextView.frame != bounds {
            backingTextView.frame = bounds
        }
        handleBackingTextViewLayout()
    }

    private func handleBackingTextViewLayout() {
        let overlaySize = imageOverlayContainer.bounds.size
        if overlaySize != backingTextView.contentSize {
            imageOverlayContainer.frame = CGRect(origin: .zero, size: backingTextView.contentSize)
            backingTextView.bringSubviewToFront(imageOverlayContainer)
        }
        if backingTextView.bounds.width != lastImageLayoutWidth {
            lastImageLayoutWidth = backingTextView.bounds.width
            // 宽度变化不再全篇枚举附件：TextKit 2 为可见 fragment 重新询问 attachmentBounds，
            // 随后合并一次可见视口对账即可同步兜底层与缩略图目标尺寸。
            scheduleImageReconciliation()
        }
        if isFormatPanelPresented, let panel = cachedFormatPanel {
            updateFormatPanelBottomInset(panel: panel)
        }
    }

    override public func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else {
            imageVerificationWorkItem?.cancel()
            imageVerificationWorkItem = nil
            if isFormatPanelPresented {
                finishFormatPanelPresentation(dismissSheet: false)
            }
            return
        }
        if !pendingImagePresentation.contentIDs.isEmpty {
            scheduleImagePresentation()
        }
        scheduleImageReconciliation()
    }

    // MARK: - 文档

    public var document: NSAttributedString {
        get { NSAttributedString(attributedString: textStorage) }
        set { setDocument(newValue) }
    }

    /// 快速比较外部文档是否与当前底层存储一致（供 `YQEditorView.Coordinator` 避免暴露 `textStorage`）。
    func matchesDocument(_ attributed: NSAttributedString) -> Bool {
        textStorage.length == attributed.length && textStorage.isEqual(to: attributed)
    }

    public func setDocument(_ attributedString: NSAttributedString) {
        let previousSelection = selectedRange
        preCompositionContext = nil
        pendingTypingOverrideLocation = nil
        isSyncing = true
        session.setDocument(attributedString)
        backingTextView.selectedRange = clamp(previousSelection)
        isSyncing = false

        pruneImageOverlays()
        needsImagePrune = false
        scheduleImageReconciliation()
        updateTypingAttributes()
        // 换了文档就不能再撤销回去，否则撤销会把上一篇内容贴进当前文档。
        activeUndoManager?.removeAllActions()
        refreshToolbarState()
    }

    // MARK: - 命令

    public func perform(_ command: YQEditorCommand) {
        guard backingTextView.markedTextRange == nil else { return }
        let selection = selectedRange

        switch command {
        case .insertImage:
            onInsertImageRequest?()
            delegate?.textViewDidRequestInsertImage(self)
            return
        case .undo:
            pendingTypingOverrideLocation = nil
            activeUndoManager?.undo()
            refreshToolbarState()
            return
        case .redo:
            pendingTypingOverrideLocation = nil
            activeUndoManager?.redo()
            refreshToolbarState()
            return
        case .setTextStyle, .setList, .indent:
            pendingTypingOverrideLocation = nil
        case let .toggleEmphasis(emphasis):
            // 无选区（仅光标）时直接切换 typingAttributes，支持“先点格式再打字”，不产生空撤销记录。
            if selection.length == 0 {
                let active = YQParagraphEditing.emphases(in: backingTextView.typingAttributes).contains(emphasis)
                let updated = YQParagraphEditing.applying(
                    emphasis,
                    enabled: !active,
                    to: backingTextView.typingAttributes,
                    theme: theme
                )
                applyTypingAttributes(updated)
                pendingTypingOverrideLocation = selection.location
                refreshToolbarState()
                return
            }
        case let .setHighlight(color):
            if selection.length == 0 {
                let updated = YQParagraphEditing.applyingHighlight(color, to: backingTextView.typingAttributes)
                applyTypingAttributes(updated)
                pendingTypingOverrideLocation = selection.location
                refreshToolbarState()
                return
            }
        case let .setTextColor(color):
            if selection.length == 0 {
                var updated = backingTextView.typingAttributes
                updated[.foregroundColor] = color ?? theme.textColor
                applyTypingAttributes(updated)
                pendingTypingOverrideLocation = selection.location
                refreshToolbarState()
                return
            }
        }

        let isListOrIndentCommand: Bool = switch command {
        case .setList, .indent: true
        default: false
        }
        let oldParagraphStart: Int
        let oldMarkerLength: Int
        let lengthBefore = textStorage.length
        if isListOrIndentCommand, textStorage.length > 0 {
            let oldParagraph = YQParagraphEditing.paragraphRange(in: textStorage, at: selection.location)
            oldParagraphStart = oldParagraph.location
            oldMarkerLength = YQParagraphEditing.listMarkerLength(in: textStorage, paragraph: oldParagraph)
        } else {
            oldParagraphStart = 0
            oldMarkerLength = 0
        }

        performInPlaceSessionEdit(restoringSelection: isListOrIndentCommand ? nil : selection) {
            switch command {
            case let .setTextStyle(textStyle):
                session.setTextStyle(textStyle, in: selection)
            case let .setList(listKind):
                session.setList(listKind, in: selection)
            case let .toggleEmphasis(emphasis):
                session.toggleEmphasis(emphasis, in: selection)
            case let .setHighlight(color):
                session.setHighlight(color, in: selection)
            case let .setTextColor(color):
                session.setTextColor(color, in: selection)
            case let .indent(delta):
                session.indent(delta: delta, in: selection)
            case .insertImage, .undo, .redo:
                break
            }
            if isListOrIndentCommand {
                backingTextView.selectedRange = adjustedSelectionAfterListEdit(
                    originalSelection: selection,
                    oldParagraphStart: oldParagraphStart,
                    oldMarkerLength: oldMarkerLength,
                    lengthBefore: lengthBefore
                )
            }
        }
        recordUndo(beforeSelection: selection, actionName: undoActionName(for: command))
        notifyChange()
        refreshToolbarState()
    }

    /// 列表切换或缩进改动前缀长度后，精确修正光标/选区位置：
    /// 空行或段落内无选区时，保证光标落在最新符号/编号之后；多字选区保持起止相对偏移。
    private func adjustedSelectionAfterListEdit(
        originalSelection: NSRange,
        oldParagraphStart: Int,
        oldMarkerLength: Int,
        lengthBefore: Int
    ) -> NSRange {
        guard textStorage.length > 0 else {
            return NSRange(location: 0, length: 0)
        }
        let probeLocation = min(oldParagraphStart, textStorage.length)
        let newParagraph = YQParagraphEditing.paragraphRange(in: textStorage, at: probeLocation)
        let newMarkerLength = YQParagraphEditing.listMarkerLength(in: textStorage, paragraph: newParagraph)
        let markerDelta = newMarkerLength - oldMarkerLength

        if originalSelection.length == 0 {
            let shifted = max(originalSelection.location + markerDelta, newParagraph.location + newMarkerLength)
            return NSRange(location: min(shifted, textStorage.length), length: 0)
        }
        let newStart = min(max(originalSelection.location + markerDelta, newParagraph.location + newMarkerLength), textStorage.length)
        let totalDelta = textStorage.length - lengthBefore
        let newEnd = min(max(NSMaxRange(originalSelection) + totalDelta, newStart), textStorage.length)
        return NSRange(location: newStart, length: max(newEnd - newStart, 0))
    }

    /// 插入内存中的 `UIImage`（独占一段）；无原始文件时使用。
    public func insertImage(_ image: UIImage) {
        guard let source = YQImageDataSource.encoded(from: image) else {
            EditorLogger.image.warning("编码内存 UIImage 失败，放弃插入")
            return
        }
        insertImage(source: source)
    }

    /// 插入本地磁盘图片文件（推荐）：元数据、缩略图与原图均按需流式读取，不常驻内存。
    public func insertImage(fileURL: URL) {
        insertImage(source: .file(fileURL))
    }

    /// 插入相册原始压缩数据；避免主线程再次编码大图。
    public func insertImage(originalData: Data) {
        insertImage(source: .data(originalData))
    }

    /// 插入统一数据源图片（支持 `.file` / `.data` / `.provider`）。
    public func insertImage(source: YQImageDataSource) {
        guard backingTextView.markedTextRange == nil else { return }
        let selection = selectedRange
        pendingTypingOverrideLocation = nil
        preCompositionContext = nil
        isSyncing = true
        let (caret, insertedAttachment) = session.insertImageReturningAttachment(
            source: source,
            at: selection,
            maxWidth: imageAvailableWidth
        )
        guard let insertedAttachment else {
            isSyncing = false
            return
        }
        backingTextView.selectedRange = NSRange(location: min(caret, textStorage.length), length: 0)
        isSyncing = false

        recordUndo(beforeSelection: selection, actionName: localization.insertImage)
        updateTypingAttributes()
        scheduleImagePresentation(for: [insertedAttachment], scrollIntoView: true)
        scheduleImageReconciliation()
        notifyChange()
        refreshToolbarState()
    }

    // MARK: - 工具条状态

    private func refreshToolbarState() {
        let selection = selectedRange
        var state = YQEditorState()
        // 不能把 `selection.location` 夹紧成 `length - 1`：
        // 文档以 `\n` 结尾且光标在文末空段时，`length - 1` 会落回上一段的换行符导致样式误判。
        let style = session.style(at: selection.location)
        state.textStyle = style.textStyle
        state.listKind = style.listKind
        state.indentLevel = style.indentLevel
        // 无选区时以 typingAttributes 作为唯一真相源，确保“先点格式再打字”按钮立即高亮。
        if selection.length > 0 {
            state.emphases = emphases(in: selection)
            state.highlightColor = session.highlightColor(in: selection)
        } else {
            state.emphases = YQParagraphEditing.emphases(in: backingTextView.typingAttributes)
            state.highlightColor = YQParagraphEditing.highlightColor(
                in: backingTextView.typingAttributes,
                defaultColor: theme.defaultHighlightColor
            )
        }
        state.canUndo = activeUndoManager?.canUndo ?? false
        state.canRedo = activeUndoManager?.canRedo ?? false
        toolbar.update(state: state)
        if currentState != state {
            currentState = state
            onStateChange?(state)
            delegate?.textView(self, didChangeState: state)
        }
        pushPanelState()
    }

    private func emphases(in probe: NSRange) -> Set<YQParagraphEditing.Emphasis> {
        var result: Set<YQParagraphEditing.Emphasis> = []
        for emphasis in YQParagraphEditing.Emphasis.allCases where session.hasEmphasis(emphasis, in: probe) {
            result.insert(emphasis)
        }
        return result
    }

    // MARK: - 原地编辑与同步

    /// 在 `textStorage` 上原地执行内核修改，屏蔽编辑期间的代理重入并恢复选区与 typingAttributes。
    private func performInPlaceSessionEdit(
        restoringSelection selection: NSRange? = nil,
        _ body: () -> Void
    ) {
        guard !isSyncing, backingTextView.markedTextRange == nil else { return }
        isSyncing = true
        body()
        if let selection {
            backingTextView.selectedRange = clamp(selection)
        }
        isSyncing = false
        updateTypingAttributes()
        scheduleImageReconciliation()
    }

    /// 删除、撤销或整篇替换后，TextKit 不保证立即销毁已挂载到画布上的图片层；
    /// 仅回收当前编辑器实例注册表中已离开文档的旧视图，不影响其他编辑器实例。
    private func pruneImageOverlays() {
        let liveIDs = imageAttachmentIDs()
        imageDisplayRegistry.prune(keeping: liveIDs)
    }

    private func imageAttachmentIDs() -> Set<UUID> {
        Set(imageAttachments().map(\.content.id))
    }

    /// 覆盖 UITextView、输入法候选、粘贴与程序化编辑。附件模型不会因此改变，
    /// 但 TextKit 可能先卸载 provider view；统一交给下一轮可见附件对账恢复。
    @objc private func textStorageDidProcessEditing(_: Notification) {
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
        guard onTextChange != nil || delegate != nil else { return }
        let snapshot = document
        onTextChange?(snapshot)
        delegate?.textView(self, didChangeDocument: snapshot)
    }

    private func applyTypingAttributes(_ attributes: [NSAttributedString.Key: Any]) {
        backingTextView.typingAttributes = attributes
        lastResolvedTypingAttributes = attributes
    }

    private func updateTypingAttributes() {
        let selection = selectedRange
        let style = session.style(at: selection.location)
        var baseFont = theme.font(
            for: style.textStyle,
            contentSizeCategory: traitCollection.preferredContentSizeCategory
        )
        var attributes: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: theme.textColor,
            .paragraphStyle: YQParagraphEditing.makeParagraphStyle(for: style, theme: theme),
            YQTextAttribute.paragraphStyle: style.encoded,
        ]

        if textStorage.length > 0 {
            let paragraph = YQParagraphEditing.paragraphRange(in: textStorage, at: selection.location)
            // 仅当段落包含实体字符时才继承其真实属性；文末 0 字符空段完全以 session.style(at:) 托管值为准。
            if paragraph.length > 0, paragraph.location < textStorage.length {
                let paragraphAttrs = textStorage.attributes(at: paragraph.location, effectiveRange: nil)
                if let paragraphStyle = paragraphAttrs[.paragraphStyle] {
                    attributes[.paragraphStyle] = paragraphStyle
                }
                if let encoded = paragraphAttrs[YQTextAttribute.paragraphStyle] {
                    attributes[YQTextAttribute.paragraphStyle] = encoded
                }
            }

            // 探测参考字符的行内样式：优先取光标前一个组成字符序列，跳过附件与所有列表前缀。
            if let inlineProbe = inlineAttributeProbeLocation(for: selection, in: paragraph) {
                let existing = textStorage.attributes(at: inlineProbe, effectiveRange: nil)
                if existing[.attachment] == nil, existing[YQTextAttribute.listMarker] == nil {
                    if let existingFont = existing[.font] as? UIFont {
                        let existingTraits = existingFont.fontDescriptor.symbolicTraits
                        // 同时同步粗体与斜体状态：这样在标题下手动取消粗体后继续输入也会保持非粗体。
                        var resolvedFont = YQParagraphEditing.fontByUpdatingEmphasis(
                            baseFont,
                            emphasis: .bold,
                            enabled: existingTraits.contains(.traitBold)
                        )
                        resolvedFont = YQParagraphEditing.fontByUpdatingEmphasis(
                            resolvedFont,
                            emphasis: .italic,
                            enabled: existingTraits.contains(.traitItalic)
                        )
                        baseFont = resolvedFont
                        attributes[.font] = baseFont
                    }
                    if let underline = existing[.underlineStyle] as? Int, underline != 0 {
                        attributes[.underlineStyle] = underline
                    }
                    // 清单勾选派生的删除线不能漏进 typingAttributes，仅继承用户手写删除线。
                    if existing[YQTextAttribute.checklistStrike] == nil,
                       let strike = existing[.strikethroughStyle] as? Int,
                       strike != 0
                    {
                        attributes[.strikethroughStyle] = strike
                    }
                    if let highlightStyle = existing[.textHighlightStyle] {
                        attributes[.textHighlightStyle] = highlightStyle
                        if let scheme = existing[.textHighlightColorScheme] {
                            attributes[.textHighlightColorScheme] = scheme
                        } else {
                            attributes[.textHighlightColorScheme] = theme.defaultHighlightColor.textHighlightColorScheme
                        }
                    } else if let legacyBackground = existing[.backgroundColor] {
                        attributes[.backgroundColor] = legacyBackground
                    }
                    if let color = existing[.foregroundColor] as? UIColor {
                        let isCheckedChecklist = style.listKind == .checklist && style.checklistState == .checked
                        if !isCheckedChecklist || !color.isEqual(theme.secondaryTextColor) {
                            attributes[.foregroundColor] = color
                        }
                    }
                }
            }
        }
        applyTypingAttributes(attributes)
    }

    /// 定位用于推导 `typingAttributes` 的参考字符索引：
    /// 优先取光标前一个完整字符（按组成字符序列防切分 Emoji 代理对），回退到段落正文首字符。
    private func inlineAttributeProbeLocation(for selection: NSRange, in paragraph: NSRange) -> Int? {
        guard textStorage.length > 0 else { return nil }
        let string = textStorage.string as NSString
        let markerLength = YQParagraphEditing.listMarkerLength(in: textStorage, paragraph: paragraph)
        let contentStart = paragraph.location + markerLength

        if selection.location > contentStart {
            let previousIndex = min(selection.location - 1, textStorage.length - 1)
            let composed = string.rangeOfComposedCharacterSequence(at: previousIndex)
            if composed.location >= contentStart, composed.location < textStorage.length {
                return composed.location
            }
        }
        if contentStart < paragraph.location + paragraph.length, contentStart < textStorage.length {
            let char = string.character(at: contentStart)
            if char != 0x0A {
                return contentStart
            }
        }
        return nil
    }

    // MARK: - 中文 IME 组词提交自愈

    /// 首次进入 IME 组词状态时记录组词起点与组词前的完整属性快照。
    private func capturePreCompositionContextIfNeeded() {
        guard preCompositionContext == nil, let markedRange = backingTextView.markedTextRange else { return }
        let startLocation = backingTextView.offset(
            from: backingTextView.beginningOfDocument,
            to: markedRange.start
        )
        guard startLocation >= 0 else { return }
        let snapshot = lastResolvedTypingAttributes.isEmpty
            ? backingTextView.typingAttributes
            : lastResolvedTypingAttributes
        preCompositionContext = PreCompositionContext(
            startLocation: startLocation,
            attributes: snapshot
        )
    }

    /// 中文 IME 提交候选词后，UIKit 会剥离自定义属性 `YQTextAttribute.paragraphStyle`，
    /// 且空段首字可能被回退成前一个 `\n` 的正文字体；此处基于组词前快照原地补齐。
    private func repairCommittedCompositionIfNeeded() {
        guard backingTextView.markedTextRange == nil, let context = preCompositionContext else { return }
        preCompositionContext = nil

        let selection = selectedRange
        let endLocation = min(selection.location, textStorage.length)
        let startLocation = min(max(context.startLocation, 0), endLocation)
        let committedRange = NSRange(location: startLocation, length: endLocation - startLocation)
        guard committedRange.length > 0 else { return }

        var missingParagraphStyle = false
        textStorage.enumerateAttributes(in: committedRange, options: []) { attrs, _, stop in
            if attrs[.attachment] == nil, attrs[YQTextAttribute.paragraphStyle] == nil {
                missingParagraphStyle = true
                stop.pointee = true
            }
        }
        guard missingParagraphStyle else { return }

        var attributesToApply: [NSAttributedString.Key: Any] = [:]
        let keysToRestore: [NSAttributedString.Key] = [
            YQTextAttribute.paragraphStyle,
            .paragraphStyle,
            .font,
            .foregroundColor,
            .underlineStyle,
            .strikethroughStyle,
            .textHighlightStyle,
            .textHighlightColorScheme,
            .backgroundColor,
        ]
        for key in keysToRestore {
            if let value = context.attributes[key] {
                attributesToApply[key] = value
            }
        }
        guard !attributesToApply.isEmpty else { return }

        isSyncing = true
        session.performStorageEdit {
            textStorage.enumerateAttributes(in: committedRange, options: []) { attrs, runRange, _ in
                guard attrs[.attachment] == nil else { return }
                textStorage.addAttributes(attributesToApply, range: runRange)
            }
        }
        backingTextView.selectedRange = clamp(selection)
        isSyncing = false
        EditorLogger.editor.debug(
            "中文输入法提交补齐段落样式（range=\(NSStringFromRange(committedRange), privacy: .public)）"
        )
    }

    /// 系统自动纠错/拼写替换不经过 `markedTextRange`，整词替换时会保留 `.font` 但剥离自定义键
    /// `YQTextAttribute.paragraphStyle`；此处按同段残留或字号匹配的最近解析样式原地补回。
    private func repairMissingParagraphStyleInCurrentParagraph() {
        guard backingTextView.markedTextRange == nil, textStorage.length > 0 else { return }
        let selection = selectedRange
        let paragraph = YQParagraphEditing.paragraphRange(in: textStorage, at: selection.location)
        guard paragraph.length > 0, paragraph.location < textStorage.length else { return }
        let writable = YQParagraphEditing.writableRange(for: paragraph, in: textStorage)
        guard writable.length > 0 else { return }

        var missingRanges: [NSRange] = []
        var existingEncodedInParagraph: String?
        var firstMissingFont: UIFont?
        textStorage.enumerateAttributes(in: writable, options: []) { attrs, runRange, _ in
            guard attrs[.attachment] == nil else { return }
            if let encoded = attrs[YQTextAttribute.paragraphStyle] as? String {
                if existingEncodedInParagraph == nil {
                    existingEncodedInParagraph = encoded
                }
            } else {
                missingRanges.append(runRange)
                if firstMissingFont == nil {
                    firstMissingFont = attrs[.font] as? UIFont
                }
            }
        }
        guard !missingRanges.isEmpty else { return }

        func matchesFontSize(_ encoded: String) -> Bool {
            guard let font = firstMissingFont else { return false }
            let candidate = YQParagraphStyle(encoded: encoded)
            let expectedSize = theme.font(
                for: candidate.textStyle,
                contentSizeCategory: traitCollection.preferredContentSizeCategory
            ).pointSize
            return abs(font.pointSize - expectedSize) <= 1.0
        }

        let fallbackEncoded: String? = {
            if let existingEncodedInParagraph {
                return existingEncodedInParagraph
            }
            if let lastEncoded = lastResolvedTypingAttributes[YQTextAttribute.paragraphStyle] as? String,
               matchesFontSize(lastEncoded)
            {
                return lastEncoded
            }
            if paragraph.location > 0,
               let prevEncoded = textStorage.attribute(
                   YQTextAttribute.paragraphStyle,
                   at: paragraph.location - 1,
                   effectiveRange: nil
               ) as? String,
               matchesFontSize(prevEncoded)
            {
                return prevEncoded
            }
            return nil
        }()
        guard let fallbackEncoded else { return }

        let style = YQParagraphStyle(encoded: fallbackEncoded)
        let paragraphStyle = YQParagraphEditing.makeParagraphStyle(for: style, theme: theme)
        isSyncing = true
        session.performStorageEdit {
            for runRange in missingRanges {
                textStorage.addAttributes(
                    [
                        YQTextAttribute.paragraphStyle: fallbackEncoded,
                        .paragraphStyle: paragraphStyle,
                    ],
                    range: runRange
                )
            }
        }
        backingTextView.selectedRange = clamp(selection)
        isSyncing = false
        EditorLogger.editor.debug(
            "系统自动纠错替换补齐段落样式（range=\(NSStringFromRange(writable), privacy: .public), style=\(fallbackEncoded, privacy: .public)）"
        )
    }

    // MARK: - 格式面板

    private func makeOrGetFormatPanel() -> TextFormattingPanel {
        if let cachedFormatPanel {
            return cachedFormatPanel
        }
        let panel = TextFormattingPanel(
            theme: theme,
            contentSizeCategory: traitCollection.preferredContentSizeCategory,
            localization: localization
        )
        cachedFormatPanel = panel
        return panel
    }

    private func invalidateFormatPanelIfNotPresented() {
        guard let panel = cachedFormatPanel else { return }
        if panel.viewController.presentingViewController == nil, !panel.viewController.isBeingPresented {
            cachedFormatPanel = nil
        } else {
            panel.updateTintColor(theme.tintColor)
            pushPanelState()
        }
    }

    func presentFormatPanel() {
        guard !isFormatPanelPresented, let presenter = presentingController else { return }
        let panel = makeOrGetFormatPanel()
        panel.onCommand = { [weak self] command in self?.perform(command) }
        panel.onFinish = { [weak self] in self?.dismissFormatPanel() }
        panel.onDidDismiss = { [weak self] in self?.finishFormatPanelPresentation(dismissSheet: false) }

        // 对齐 iPhone 备忘录：弹出格式面板时不调用 resignFirstResponder，
        // 改为以零高空 inputView 收起软键盘并隐藏工具条，保持光标与文字选区手柄持续可见。
        isFormatPanelPresented = true
        backingTextView.inputView = keyboardSuppressionInputView
        backingTextView.inputAccessoryView = nil
        backingTextView.reloadInputViews()
        if !backingTextView.isFirstResponder {
            _ = backingTextView.becomeFirstResponder()
        }

        updateFormatPanelBottomInset(panel: panel)
        scrollSelectionVisibleAboveFormatPanel(animated: true)
        pushPanelState(force: true)
        panel.present(from: presenter) { [weak self, weak panel] in
            guard let self, let panel, self.isFormatPanelPresented else { return }
            self.updateFormatPanelBottomInset(panel: panel)
            self.scrollSelectionVisibleAboveFormatPanel(animated: true)
        }
    }

    /// 主动关闭格式面板并恢复系统键盘、工具条与底部滚动留白（内部可见，便于单测）。
    func dismissFormatPanel() {
        finishFormatPanelPresentation(dismissSheet: true)
    }

    /// 幂等还原格式面板打开前的所有状态（覆盖点关闭按钮、手势下拉与离开窗口三种退出路径）。
    private func finishFormatPanelPresentation(dismissSheet: Bool) {
        guard isFormatPanelPresented else { return }
        isFormatPanelPresented = false
        formatPanelBottomInset = 0
        applyEffectiveContentInsets()
        backingTextView.inputView = nil
        backingTextView.inputAccessoryView = desiredInputAccessoryView

        if dismissSheet,
           let panel = cachedFormatPanel,
           panel.viewController.presentingViewController != nil
        {
            panel.dismiss(animated: true) { [weak self] in
                guard let self else { return }
                self.backingTextView.reloadInputViews()
                if !self.backingTextView.isFirstResponder {
                    _ = self.backingTextView.becomeFirstResponder()
                }
            }
        } else {
            backingTextView.reloadInputViews()
            if window != nil, !backingTextView.isFirstResponder {
                _ = backingTextView.becomeFirstResponder()
            }
        }
    }

    private func applyEffectiveContentInsets() {
        var effective = baseContentInset
        effective.bottom += formatPanelBottomInset
        if backingTextView.contentInset != effective {
            backingTextView.contentInset = effective
        }
        var indicatorInsets = backingTextView.verticalScrollIndicatorInsets
        if indicatorInsets.bottom != effective.bottom {
            indicatorInsets.bottom = effective.bottom
            backingTextView.verticalScrollIndicatorInsets = indicatorInsets
        }
    }

    private func updateFormatPanelBottomInset(panel: TextFormattingPanel) {
        let inset = computeFormatPanelBottomInset(panel: panel)
        guard abs(formatPanelBottomInset - inset) > 0.5 else { return }
        formatPanelBottomInset = inset
        applyEffectiveContentInsets()
    }

    /// 计算格式面板与编辑区底部的实际重叠高度，并扣除系统已计入 `adjustedContentInset` 的安全区。
    private func computeFormatPanelBottomInset(panel: TextFormattingPanel) -> CGFloat {
        guard let window else { return panel.presentedHeight }
        let editorFrame = convert(bounds, to: window)
        let panelTopY: CGFloat
        if panel.viewController.view.window === window {
            let panelFrame = panel.viewController.view.convert(panel.viewController.view.bounds, to: window)
            if panelFrame.height > 1 {
                panelTopY = panelFrame.minY
            } else {
                panelTopY = window.bounds.maxY - (panel.presentedHeight + window.safeAreaInsets.bottom)
            }
        } else {
            panelTopY = window.bounds.maxY - (panel.presentedHeight + window.safeAreaInsets.bottom)
        }
        let overlap = max(editorFrame.maxY - panelTopY, 0)
        let automaticBottomSafeArea = max(
            backingTextView.adjustedContentInset.bottom - backingTextView.contentInset.bottom,
            0
        )
        return max(overlap - automaticBottomSafeArea, 0)
    }

    /// 格式面板弹出后，若当前光标或选区末端被底部面板遮挡，平滑上滚使其完整露在面板上方。
    private func scrollSelectionVisibleAboveFormatPanel(animated: Bool) {
        guard backingTextView.bounds.height > 0 else { return }
        let targetOffset = min(NSMaxRange(selectedRange), textStorage.length)
        guard let position = backingTextView.position(
            from: backingTextView.beginningOfDocument,
            offset: targetOffset
        ) else { return }

        let caret = backingTextView.caretRect(for: position)
        guard !caret.isNull, !caret.isInfinite else { return }

        let padding: CGFloat = 16
        let visibleBottom = backingTextView.contentOffset.y
            + backingTextView.bounds.height
            - backingTextView.adjustedContentInset.bottom
            - padding
        guard caret.maxY > visibleBottom else { return }

        let delta = caret.maxY - visibleBottom
        let minimumOffset = -backingTextView.adjustedContentInset.top
        let maximumOffset = max(
            backingTextView.contentSize.height
                + backingTextView.adjustedContentInset.bottom
                - backingTextView.bounds.height,
            minimumOffset
        )
        let desiredY = min(max(backingTextView.contentOffset.y + delta, minimumOffset), maximumOffset)
        backingTextView.setContentOffset(CGPoint(x: backingTextView.contentOffset.x, y: desiredY), animated: animated)
    }

    /// 面板可见时把光标处状态推回去，样式条与粗体/斜体按钮才会显示当前值。
    private func pushPanelState(force: Bool = false) {
        let panel: TextFormattingPanel
        if force {
            panel = makeOrGetFormatPanel()
        } else if let existing = cachedFormatPanel,
                  isFormatPanelPresented || existing.viewController.presentingViewController != nil
        {
            panel = existing
        } else {
            return
        }

        let (descriptor, currentEmphases, currentHighlightColor) = makeFormattingDescriptorWithHighlight()
        panel.update(
            descriptor: descriptor,
            emphases: currentEmphases,
            highlightColor: currentHighlightColor
        )
    }

    /// 构造推给系统格式面板的描述符与强调集合（内部可见，便于单测直接断言面板选中态）。
    func makeFormattingDescriptor() -> (
        descriptor: UITextFormattingViewController.FormattingDescriptor,
        emphases: Set<YQParagraphEditing.Emphasis>
    ) {
        let result = makeFormattingDescriptorWithHighlight()
        return (result.descriptor, result.emphases)
    }

    private func makeFormattingDescriptorWithHighlight() -> (
        descriptor: UITextFormattingViewController.FormattingDescriptor,
        emphases: Set<YQParagraphEditing.Emphasis>,
        highlightColor: YQHighlightColor?
    ) {
        let selection = selectedRange
        var descriptor: UITextFormattingViewController.FormattingDescriptor
        let currentEmphases: Set<YQParagraphEditing.Emphasis>
        let currentHighlightColor: YQHighlightColor?
        if selection.length > 0 {
            let safeSelection = clamp(selection)
            descriptor = UITextFormattingViewController.FormattingDescriptor(string: textStorage, range: safeSelection)
            currentEmphases = emphases(in: safeSelection)
            currentHighlightColor = session.highlightColor(in: safeSelection)
        } else {
            descriptor = UITextFormattingViewController.FormattingDescriptor(attributes: backingTextView.typingAttributes)
            currentEmphases = YQParagraphEditing.emphases(in: backingTextView.typingAttributes)
            currentHighlightColor = YQParagraphEditing.highlightColor(
                in: backingTextView.typingAttributes,
                defaultColor: theme.defaultHighlightColor
            )
        }
        // 样式与列表状态来自自定义段落模型，直接传 `selection.location` 以准确识别文末空段与 0 字符空文档。
        let currentStyle = session.style(at: selection.location)
        descriptor.formattingStyleKey = currentStyle.textStyle.rawValue
        switch currentStyle.listKind {
        case .bulleted:
            descriptor.textLists = [.disc]
        case .dashed:
            descriptor.textLists = [.hyphen]
        case .numbered:
            descriptor.textLists = [.decimal]
        case .none, .checklist:
            descriptor.textLists = []
        }
        if let currentHighlightColor {
            descriptor.highlights = [currentHighlightColor.formattingHighlight]
        } else {
            descriptor.highlights = []
        }
        return (descriptor, currentEmphases, currentHighlightColor)
    }

    private var presentingController: UIViewController? {
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        guard let top, !top.isBeingDismissed else { return nil }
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

    /// 把刚执行完的命令注册为撤销记录：只拷受影响段落，无实际改动时不入栈。
    private func recordUndo(beforeSelection: NSRange, actionName: String? = nil) {
        guard let edit = session.lastEdit, let undoManager = activeUndoManager else { return }
        let afterText = textStorage.attributedSubstring(from: clamp(edit.after))
        // target 作用于命令之后的文档，所以用 `after` 范围换回 `before` 内容；inverse 反之。
        let record = UndoRecord(
            target: Snapshot(range: edit.after, text: edit.beforeText, selection: beforeSelection),
            inverse: Snapshot(range: edit.before, text: afterText, selection: selectedRange)
        )
        let needsAutoGroup = !undoManager.groupsByEvent && undoManager.groupingLevel == 0
        if needsAutoGroup {
            undoManager.beginUndoGrouping()
        }
        undoManager.registerUndo(withTarget: self, selector: #selector(restore(_:)), object: record)
        if let actionName, !actionName.isEmpty {
            undoManager.setActionName(actionName)
        }
        if needsAutoGroup {
            undoManager.endUndoGrouping()
        }
    }

    private func undoActionName(for command: YQEditorCommand) -> String {
        switch command {
        case let .setTextStyle(style): localization.name(for: style)
        case let .setList(kind): localization.name(for: kind)
        case let .toggleEmphasis(emphasis): localization.name(for: emphasis)
        case .setHighlight: localization.highlight
        case .setTextColor: localization.format
        case let .indent(delta): delta >= 0 ? localization.indent : localization.outdent
        case .insertImage: localization.insertImage
        case .undo: localization.undo
        case .redo: localization.redo
        }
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
        if NSMaxRange(snapshot.range) > textStorage.length {
            EditorLogger.editor.warning(
                "撤销范围超出当前文档长度，已安全裁剪（range=\(NSStringFromRange(snapshot.range), privacy: .public), length=\(self.textStorage.length)）"
            )
        }
        preCompositionContext = nil
        pendingTypingOverrideLocation = nil
        isSyncing = true
        session.replace(snapshot.range, with: snapshot.text)
        backingTextView.selectedRange = clamp(snapshot.selection)
        isSyncing = false
        pruneImagesIfNeeded()
        scheduleImageReconciliation()
        updateTypingAttributes()
    }

    private func clamp(_ range: NSRange) -> NSRange {
        let length = textStorage.length
        let location = min(max(range.location, 0), length)
        return NSRange(location: location, length: min(max(range.length, 0), length - location))
    }

    // MARK: - 外观与本地化

    private func applyLocalization() {
        accessibilityLabel = localization.editorLabel
        backingTextView.accessibilityLabel = localization.editorLabel
        toolbar.localization = localization
        invalidateFormatPanelIfNotPresented()
    }

    private func applyTheme(previous: YQEditorTheme? = nil) {
        backgroundColor = theme.backgroundColor
        backingTextView.backgroundColor = theme.backgroundColor
        tintColor = theme.tintColor
        backingTextView.tintColor = theme.tintColor
        toolbar.selectionTintColor = theme.tintColor
        session.theme = theme
        invalidateFormatPanelIfNotPresented()
        if textStorage.length == 0 {
            var updated = backingTextView.typingAttributes
            updated[.foregroundColor] = theme.textColor
            applyTypingAttributes(updated)
        } else if !isSyncing {
            reapplyThemeAttributes(previous: previous)
        }
        refreshToolbarState()
    }

    /// 换肤后重刷既有文本：文字颜色、字号与清单圆点都依赖主题，全部在单次存储事务中原地完成。
    private func reapplyThemeAttributes(previous: YQEditorTheme?) {
        guard backingTextView.markedTextRange == nil, textStorage.length > 0 else { return }
        let selection = selectedRange
        let old = previous ?? theme
        performInPlaceSessionEdit(restoringSelection: selection) {
            session.performStorageEdit {
                session.rebuildChecklistMarkers()
                // 用户自选的文字色不属于主题，只有当前色等于旧主题色（或根本没色）时才跟着换。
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
                for paragraph in YQParagraphEditing.paragraphRanges(in: session.text) {
                    let style = session.style(at: paragraph.location)
                    YQParagraphEditing.applyFont(
                        style.textStyle,
                        to: session.text,
                        range: paragraph,
                        theme: theme,
                        contentSizeCategory: traitCollection.preferredContentSizeCategory
                    )
                }
                session.normalize()
            }
        }
    }

    // MARK: - 图片布局

    /// TextKit 2 只在 viewport 被布局时为附件创建 view provider。插入图片后，
    /// 局部保证该段落完成布局并在需要时滚入视口，避免等待用户手动滑动才出现。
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
    /// 再在短延迟后确认一次，避免 provider 被 UIKit 延后卸载后留下空白。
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
    /// 不遍历整篇文档，也不主动解码视口外图片。
    private func reconcileVisibleImageViews() {
        guard textStorage.length > 0, let layoutManager = backingTextView.textLayoutManager else {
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
        guard !rangesByID.isEmpty, let layoutManager = backingTextView.textLayoutManager else { return }

        // 只保证新增图片段落完成布局，不遍历或失效整篇文档。
        for range in rangesByID.values {
            let paragraph = YQParagraphEditing.paragraphRange(in: textStorage, at: range.location)
            if let textRange = textRange(for: paragraph, in: layoutManager) {
                layoutManager.invalidateLayout(for: textRange)
                layoutManager.ensureLayout(for: textRange)
            }
        }
        backingTextView.setNeedsLayout()
        backingTextView.layoutIfNeeded()
        layoutManager.textViewportLayoutController.layoutViewport()
        mountImageViewsMissingFromTextKit(rangesByID, layoutManager: layoutManager)

        guard let scrollTargetID, let targetRange = rangesByID[scrollTargetID] else { return }
        scrollImageIntoView(targetRange, layoutManager: layoutManager)
        backingTextView.layoutIfNeeded()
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
              let fragment = layoutManager.textLayoutFragment(for: location)
        else {
            return
        }
        let targetFrame = fragment.layoutFragmentFrame.offsetBy(
            dx: backingTextView.textContainerInset.left,
            dy: backingTextView.textContainerInset.top
        )
        let viewport = CGRect(
            x: backingTextView.contentOffset.x,
            y: backingTextView.contentOffset.y + backingTextView.adjustedContentInset.top,
            width: backingTextView.bounds.width,
            height: max(
                backingTextView.bounds.height
                    - backingTextView.adjustedContentInset.top
                    - backingTextView.adjustedContentInset.bottom,
                1
            )
        )
        guard !viewport.intersects(targetFrame) else { return }

        let minimumOffset = -backingTextView.adjustedContentInset.top
        let maximumOffset = max(
            backingTextView.contentSize.height + backingTextView.adjustedContentInset.bottom - backingTextView.bounds.height,
            minimumOffset
        )
        let targetOffset = targetFrame.minY - backingTextView.adjustedContentInset.top
        backingTextView.setContentOffset(
            CGPoint(
                x: backingTextView.contentOffset.x,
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
        for (contentID, range) in rangesByID {
            guard range.location < textStorage.length,
                  let attachment = textStorage.attribute(.attachment, at: range.location, effectiveRange: nil) as? ImageAttachment,
                  attachment.content.id == contentID else { continue }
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
            let paragraph = YQParagraphEditing.paragraphRange(in: textStorage, at: range.location)
            if let paragraphRange = textRange(for: paragraph, in: layoutManager) {
                layoutManager.ensureLayout(for: paragraphRange)
                fragment = layoutManager.textLayoutFragment(for: location)
            }
        }
        guard let fragment else { return }

        let imageView: ImageAttachmentView
        if let provider = fragment.textAttachmentViewProviders.first(where: {
            ($0.textAttachment as? ImageAttachment)?.content.id == attachment.content.id
        }) {
            if provider.view == nil {
                provider.loadView()
            }
            guard let providerView = provider.view as? ImageAttachmentView else { return }
            imageView = providerView
        } else {
            // 不构造随函数结束即释放的临时 `NSTextAttachmentViewProvider`：
            // UIKit 在 provider 销毁时会调用 `view.removeFromSuperview()`，会把刚补挂的视图立刻摘掉。
            imageView = imageDisplayRegistry.displayView(for: attachment)
        }

        let displayBounds = attachment.displayBounds(fittingWidth: imageAvailableWidth)
        let overlayFrame = CGRect(
            x: fragment.layoutFragmentFrame.minX + backingTextView.textContainerInset.left,
            y: fragment.layoutFragmentFrame.minY + backingTextView.textContainerInset.top,
            width: displayBounds.width,
            height: displayBounds.height
        )
        if imageView.superview == nil {
            EditorLogger.image.debug("触发图片视图兜底挂载（id=\(attachment.content.id.uuidString, privacy: .public)）")
            imageView.frame = overlayFrame
            backingTextView.bringSubviewToFront(imageOverlayContainer)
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
              let end = layoutManager.location(documentStart, offsetBy: NSMaxRange(range))
        else {
            return nil
        }
        return NSTextRange(location: start, end: end)
    }

    /// 图片可占用的排版宽度：文本容器宽度减左右行内边距，与正文左右边缘对齐。
    var imageAvailableWidth: CGFloat {
        let contentWidth: CGFloat
        if backingTextView.textContainer.size.width > 0 {
            contentWidth = backingTextView.textContainer.size.width
                - backingTextView.textContainer.lineFragmentPadding * 2
        } else {
            contentWidth = backingTextView.bounds.width
                - backingTextView.textContainerInset.left
                - backingTextView.textContainerInset.right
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
        gesture.delegate = gestureDelegateProxy
        return gesture
    }

    /// 精确判断触点是否落在清单圆点的实际渲染热区内（防点击行尾空白处误勾选）。
    func checklistMarkerLocation(at point: CGPoint) -> Int? {
        guard textStorage.length > 0, let position = backingTextView.closestPosition(to: point) else { return nil }
        let index = backingTextView.offset(from: backingTextView.beginningOfDocument, to: position)
        let candidates = [index, index - 1].filter { $0 >= 0 && $0 < textStorage.length }
        for candidate in candidates {
            guard textStorage.attribute(.attachment, at: candidate, effectiveRange: nil) is ChecklistAttachment,
                  let start = backingTextView.position(from: backingTextView.beginningOfDocument, offset: candidate),
                  let end = backingTextView.position(from: start, offset: 1),
                  let range = backingTextView.textRange(from: start, to: end) else { continue }
            var rect = backingTextView.firstRect(for: range)
            if rect.isNull || rect.isInfinite || rect.width <= 0 || rect.height <= 0 {
                rect = backingTextView.caretRect(for: start)
                rect.size.width = max(rect.size.width, 22)
                rect.size.height = max(rect.size.height, 22)
            }
            // 适度扩大圆点触摸热区（约 38×34pt），既便于手指点击，又不会覆盖到行尾空白区。
            let hitRect = rect.insetBy(dx: -8, dy: -6)
            if hitRect.contains(point) {
                return candidate
            }
        }
        return nil
    }

    /// 只有触点落在清单圆点热区内时，自定义 tap 才参与竞争。
    ///
    /// iOS 27 会把文本视图内部的拖拽/滚动手势也交给这个代理；它们不是自定义 tap 时
    /// 必须放行，否则普通上下拖拽被拒绝，表现为编辑区无法滚动。
    func shouldChecklistGestureReceive(_ gestureRecognizer: UIGestureRecognizer, touch: UITouch) -> Bool {
        guard gestureRecognizer === checklistTapGesture else { return true }
        return checklistMarkerLocation(at: touch.location(in: backingTextView)) != nil
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard backingTextView.markedTextRange == nil,
              textStorage.length > 0,
              let markerIndex = checklistMarkerLocation(at: gesture.location(in: backingTextView)) else { return }

        let paragraph = YQParagraphEditing.paragraphRange(in: textStorage, at: markerIndex)
        let selection = selectedRange
        // R5.4：点圆点不移动光标，原地切换后保持原选区。
        performInPlaceSessionEdit(restoringSelection: selection) {
            session.toggleChecklist(in: paragraph)
        }
        recordUndo(beforeSelection: selection, actionName: localization.checklist)
        notifyChange()
        refreshToolbarState()
    }

    // MARK: - 内部代理事件处理（由 InternalTextViewDelegate 驱动）

    fileprivate func handleDidBeginEditing() {
        // 对齐 iPhone 备忘录：编辑区聚焦或点选正文时不主动收起格式面板，由面板关闭按钮或下拉手势退出。
        onFocusChange?(true)
        delegate?.textViewDidBeginEditing(self)
    }

    fileprivate func handleDidEndEditing() {
        onFocusChange?(false)
        delegate?.textViewDidEndEditing(self)
    }

    fileprivate func handleDidChange() {
        guard !isSyncing else { return }
        if backingTextView.markedTextRange != nil {
            capturePreCompositionContextIfNeeded()
            scheduleImageReconciliation()
            notifyChange()
            refreshToolbarState()
            return
        }

        repairCommittedCompositionIfNeeded()
        repairMissingParagraphStyleInCurrentParagraph()
        pendingTypingOverrideLocation = nil

        // 跨段删除或粘贴后执行轻量列表结构自愈（补齐/剥离前缀并重算编号）；删光全文时归位空文档样式。
        if textStorage.length > 0 {
            let selection = selectedRange
            isSyncing = true
            let repaired = session.repairListIntegrity(in: selection)
            if repaired {
                var clamped = clamp(selection)
                if clamped.length == 0, textStorage.length > 0 {
                    let paragraph = YQParagraphEditing.paragraphRange(in: textStorage, at: clamped.location)
                    let markerLength = YQParagraphEditing.listMarkerLength(in: textStorage, paragraph: paragraph)
                    if markerLength > 0,
                       clamped.location >= paragraph.location,
                       clamped.location < paragraph.location + markerLength
                    {
                        clamped.location = min(paragraph.location + markerLength, textStorage.length)
                    }
                }
                backingTextView.selectedRange = clamped
            }
            isSyncing = false
            // 若文末空段刚刚输入了真实字符变为非空段，重置已落盘的文末空段样式，避免残留给后续新行。
            if !(textStorage.string as NSString).hasSuffix("\n") {
                session.resetTrailingEmptyParagraphStyle()
            }
            // UIKit 在 insertText 后会自动从 typingAttributes 剥离自定义段落属性，立即重新同步。
            updateTypingAttributes()
        } else {
            session.resetTrailingEmptyParagraphStyle()
            updateTypingAttributes()
        }
        // `session` 直接共享 `textStorage`，用户输入后无需再做任何全量同步拷贝。
        scheduleImageReconciliation()
        notifyChange()
        refreshToolbarState()
    }

    fileprivate func handleDidChangeSelection() {
        guard !isSyncing else { return }
        // 中文 IME 组词期间绝不覆盖 typingAttributes，仅在首次进入组词时捕获组词前属性快照。
        if backingTextView.markedTextRange != nil {
            capturePreCompositionContextIfNeeded()
            return
        }

        repairCommittedCompositionIfNeeded()
        repairMissingParagraphStyleInCurrentParagraph()

        // 光标落入列表前缀（项目符号/短划线/编号/清单圆点与制表符之间）时自动矫正到正文起点。
        if selectedRange.length == 0, textStorage.length > 0 {
            let paragraph = YQParagraphEditing.paragraphRange(in: textStorage, at: selectedRange.location)
            let markerLength = YQParagraphEditing.listMarkerLength(in: textStorage, paragraph: paragraph)
            if markerLength > 0,
               selectedRange.location >= paragraph.location,
               selectedRange.location < paragraph.location + markerLength
            {
                let targetLocation = min(paragraph.location + markerLength, textStorage.length)
                if selectedRange.location != targetLocation {
                    isSyncing = true
                    backingTextView.selectedRange = NSRange(location: targetLocation, length: 0)
                    isSyncing = false
                }
            }
        }

        // 空行预设行内格式后，若因格式面板收起/恢复焦点在同一光标处重入选区回调，保留用户预设。
        let shouldPreserveTypingOverride = selectedRange.length == 0
            && pendingTypingOverrideLocation == selectedRange.location
        if !shouldPreserveTypingOverride {
            pendingTypingOverrideLocation = nil
            updateTypingAttributes()
        }
        refreshToolbarState()
        delegate?.textView(self, didChangeSelection: selectedRange)
    }

    fileprivate func handleScrollViewWillBeginDragging() {
        delegate?.textViewWillBeginDragging(self)
    }

    fileprivate func handleScrollViewDidEndDragging(willDecelerate decelerate: Bool) {
        if !decelerate {
            scheduleImageReconciliation()
        }
        delegate?.textViewDidEndDragging(self, willDecelerate: decelerate)
    }

    fileprivate func handleScrollViewDidEndDecelerating() {
        scheduleImageReconciliation()
        delegate?.textViewDidEndDecelerating(self)
    }

    fileprivate func handleScrollViewDidEndScrollingAnimation() {
        scheduleImageReconciliation()
    }

    fileprivate func handleScrollViewDidScroll(_ scrollView: UIScrollView) {
        if !scrollView.isTracking, !scrollView.isDecelerating {
            scheduleImageReconciliation()
        }
        delegate?.textViewDidScroll(self)
    }

    /// 图片的单击查看走系统文本项主操作；未监听图片点击时返回 `nil` 保留系统默认行为。
    fileprivate func handlePrimaryAction(for textItem: UITextItem) -> UIAction? {
        guard case let .textAttachment(attachment) = textItem.content,
              let imageAttachment = attachment as? ImageAttachment,
              onImageTap != nil || delegate != nil else { return nil }
        return UIAction { [weak self] _ in self?.handleImageTap(imageAttachment) }
    }

    /// 图片点击的可测执行路径：只把原图数据源句柄交给宿主，不移动选区、不改文档。
    @discardableResult
    func handleImageTap(_ attachment: ImageAttachment) -> Bool {
        guard onImageTap != nil || delegate != nil else { return false }
        onImageTap?(attachment.content)
        delegate?.textView(self, didTapImage: attachment.content)
        return true
    }

    fileprivate func handleShouldChangeText(in range: NSRange, replacementText text: String) -> Bool {
        guard backingTextView.markedTextRange == nil, !isSyncing else { return true }

        // 1. 回车换行与列表延续 / 空项退出 / 标题回落正文。
        if text == "\n" {
            pendingTypingOverrideLocation = nil
            preCompositionContext = nil
            var caret = range.location
            performInPlaceSessionEdit {
                caret = session.insertNewline(at: range)
                backingTextView.selectedRange = NSRange(location: min(caret, textStorage.length), length: 0)
            }
            recordUndo(beforeSelection: range, actionName: localization.format)
            notifyChange()
            refreshToolbarState()
            return false
        }

        // 2. 列表行首前缀处按退格：有缩进先退一级缩进，0 级时原地退出列表并保留正文文字。
        if text.isEmpty, range.length > 0, textStorage.length > 0 {
            let paragraph = YQParagraphEditing.paragraphRange(in: textStorage, at: range.location)
            let markerLength = YQParagraphEditing.listMarkerLength(in: textStorage, paragraph: paragraph)
            if markerLength > 0,
               range.location >= paragraph.location,
               NSMaxRange(range) <= paragraph.location + markerLength
            {
                pendingTypingOverrideLocation = nil
                let selectionBefore = selectedRange
                let actionName = localization.name(for: session.style(at: paragraph.location).listKind)
                var caret = paragraph.location
                performInPlaceSessionEdit {
                    caret = session.handleListPrefixBackspace(in: range)
                    backingTextView.selectedRange = NSRange(location: min(caret, textStorage.length), length: 0)
                }
                recordUndo(beforeSelection: selectionBefore, actionName: actionName)
                notifyChange()
                refreshToolbarState()
                return false
            }
        }

        // 3. 阻止在列表前缀内部直接插入文字：把输入点矫正到正文起点。
        if !text.isEmpty, range.length == 0, textStorage.length > 0 {
            let paragraph = YQParagraphEditing.paragraphRange(in: textStorage, at: range.location)
            let markerLength = YQParagraphEditing.listMarkerLength(in: textStorage, paragraph: paragraph)
            if markerLength > 0,
               range.location >= paragraph.location,
               range.location < paragraph.location + markerLength
            {
                pendingTypingOverrideLocation = nil
                let targetLocation = min(paragraph.location + markerLength, textStorage.length)
                isSyncing = true
                backingTextView.selectedRange = NSRange(location: targetLocation, length: 0)
                isSyncing = false
                updateTypingAttributes()
                backingTextView.insertText(text)
                return false
            }
        }

        return true
    }

    // MARK: - Dynamic Type

    private func handleContentSizeCategoryChange() {
        session.contentSizeCategory = traitCollection.preferredContentSizeCategory
        invalidateFormatPanelIfNotPresented()
        guard backingTextView.markedTextRange == nil, textStorage.length > 0 else {
            updateTypingAttributes()
            return
        }
        let selection = selectedRange
        performInPlaceSessionEdit(restoringSelection: selection) {
            session.performStorageEdit {
                for paragraph in YQParagraphEditing.paragraphRanges(in: session.text) {
                    let style = session.style(at: paragraph.location)
                    YQParagraphEditing.applyFont(
                        style.textStyle,
                        to: session.text,
                        range: paragraph,
                        theme: theme,
                        contentSizeCategory: traitCollection.preferredContentSizeCategory
                    )
                }
            }
        }
    }
}

// MARK: - 私有底层 UITextView 与代理

/// 极简底层 `UITextView` 子类：只把 `layoutSubviews()` 同步给外层 `YQTextView`，
/// 严禁覆写 `delegate`，确保 UIKit 内部 `[self delegate]` 派发 100% 稳定。
@MainActor
private final class BackingTextView: UITextView {
    var onLayout: (() -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}

/// 私有内部代理：独占承接底层 `UITextView` 与 `UIScrollView` 事件并驱动 `YQTextView`。
@MainActor
private final class InternalTextViewDelegate: NSObject, UITextViewDelegate {
    weak var owner: YQTextView?

    func textViewDidBeginEditing(_: UITextView) {
        owner?.handleDidBeginEditing()
    }

    func textViewDidEndEditing(_: UITextView) {
        owner?.handleDidEndEditing()
    }

    func textViewDidChange(_: UITextView) {
        owner?.handleDidChange()
    }

    func textViewDidChangeSelection(_: UITextView) {
        owner?.handleDidChangeSelection()
    }

    func textView(
        _: UITextView,
        shouldChangeTextIn range: NSRange,
        replacementText text: String
    ) -> Bool {
        owner?.handleShouldChangeText(in: range, replacementText: text) ?? true
    }

    @available(iOS 26.0, *)
    func textView(
        _: UITextView,
        shouldChangeTextInRanges ranges: [NSValue],
        replacementText text: String
    ) -> Bool {
        guard let unionRange = unionRange(of: ranges) else { return true }
        return owner?.handleShouldChangeText(in: unionRange, replacementText: text) ?? true
    }

    func textView(
        _: UITextView,
        primaryActionFor textItem: UITextItem,
        defaultAction: UIAction
    ) -> UIAction? {
        if let owner, let action = owner.handlePrimaryAction(for: textItem) {
            return action
        }
        return defaultAction
    }

    func scrollViewWillBeginDragging(_: UIScrollView) {
        owner?.handleScrollViewWillBeginDragging()
    }

    func scrollViewDidEndDragging(_: UIScrollView, willDecelerate decelerate: Bool) {
        owner?.handleScrollViewDidEndDragging(willDecelerate: decelerate)
    }

    func scrollViewDidEndDecelerating(_: UIScrollView) {
        owner?.handleScrollViewDidEndDecelerating()
    }

    func scrollViewDidEndScrollingAnimation(_: UIScrollView) {
        owner?.handleScrollViewDidEndScrollingAnimation()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        owner?.handleScrollViewDidScroll(scrollView)
    }

    private func unionRange(of ranges: [NSValue]) -> NSRange? {
        var combined: NSRange?
        for value in ranges {
            let current = value.rangeValue
            if let existing = combined {
                combined = NSUnionRange(existing, current)
            } else {
                combined = current
            }
        }
        return combined
    }
}

/// 隔离清单圆点点击手势代理，避免 `YQTextView` 对外暴露 `UIGestureRecognizerDelegate`。
@MainActor
private final class ChecklistGestureDelegateProxy: NSObject, UIGestureRecognizerDelegate {
    weak var owner: YQTextView?

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        owner?.shouldChecklistGestureReceive(gestureRecognizer, touch: touch) ?? true
    }
}
