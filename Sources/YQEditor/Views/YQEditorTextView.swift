import UIKit

/// 编辑区内核视图：承载 TextKit 2 排版、格式命令、工具条与图片附件交互。
///
/// 与 `YQEditorSession` 共享 `textStorage` 作为唯一数据源（Single Source of Truth），
/// 所有命令和撤销都在 `textStorage` 上原地做局部更新，避免全量拷贝与整篇重排。
@MainActor
public final class YQEditorTextView: UITextView {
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

    /// 内容变更回调（用户输入、格式命令、撤销都会触发）。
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

    /// 外部可自由设置 `editor.delegate` 监听 `UITextViewDelegate` / `UIScrollViewDelegate` 事件，
    /// 底层始终由 `delegateProxy` 优先执行 SDK 内部编辑、列表与图片对账逻辑后再安全转发，
    /// 彻底杜绝外部代理覆盖导致 SDK 失效。
    public override var delegate: (any UITextViewDelegate)? {
        get { delegateProxy.externalDelegate }
        set {
            if newValue === delegateProxy {
                super.delegate = delegateProxy
                return
            }
            delegateProxy.externalDelegate = newValue
            // 重置底层代理，促使 UIScrollView 重新缓存 `responds(to:)`。
            super.delegate = nil
            super.delegate = delegateProxy
        }
    }

    /// 内部代理转发器：仅供模块内与单测直接触发真实代理路径。
    let delegateProxy = TextViewDelegateProxy()
    private let gestureDelegateProxy = ChecklistGestureDelegateProxy()

    /// 直接绑定 `self.textStorage` 的编辑内核，零双份拷贝。
    private lazy var session = YQEditorSession(
        storage: textStorage,
        theme: theme,
        contentSizeCategory: traitCollection.preferredContentSizeCategory
    )
    /// 仅供模块内单测校验单一数据源不变量。
    var editingSession: YQEditorSession { session }

    /// 实例级图片视图注册表：按编辑器隔离，彻底避免多编辑器实例间互相回收图片视图。
    let imageDisplayRegistry = ImageAttachmentDisplayRegistry()

    let toolbar: FormatToolbar
    private let imageOverlayContainer = UIView()

    /// 工具条上摆哪些按钮，默认全摆。宿主可只挑一部分（顺序即显示顺序）；
    /// 传空数组时自动隐藏键盘上方工具条，恢复非空时自动重新挂载。
    public var toolbarItems: [YQEditorToolbarItem] = YQEditorToolbarItem.allCases {
        didSet {
            toolbar.setItems(toolbarItems)
            let desiredAccessory: UIView? = toolbar.displayedItems.isEmpty ? nil : toolbar
            if inputAccessoryView !== desiredAccessory {
                inputAccessoryView = desiredAccessory
                reloadInputViews()
            }
            refreshToolbarState()
        }
    }
    /// 系统格式面板：按需创建并在换肤/系统字号变化后失效重建，确保配色与预览字体始终同步。
    private var cachedFormatPanel: TextFormattingPanel?
    /// 仅供模块内单测验证换肤后格式面板已同步更新。
    var activeFormatPanelTintColor: UIColor? { cachedFormatPanel?.viewController.view.tintColor }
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

    public init(
        theme: YQEditorTheme = .notes,
        localization: YQEditorLocalization = .system
    ) {
        self.theme = theme
        self.localization = localization
        self.toolbar = FormatToolbar(localization: localization)
        // 不要用 `super.init(usingTextLayoutManager:)`：Swift 把它当成实例初始化器，
        // 实际是类工厂方法 `+textViewUsingTextLayoutManager:`，运行时会 unrecognized selector。
        // iOS 16 起 UITextView 默认就是 TextKit 2，只要不访问 `.layoutManager` 就不会回落。
        super.init(frame: .zero, textContainer: nil)
        delegateProxy.owner = self
        gestureDelegateProxy.owner = self
        super.delegate = delegateProxy
        imageOverlayContainer.backgroundColor = .clear
        imageOverlayContainer.isUserInteractionEnabled = false
        addSubview(imageOverlayContainer)
        inputAccessoryView = toolbar
        toolbar.onCommand = { [weak self] command in self?.perform(command) }
        toolbar.onShowFormatPanel = { [weak self] in self?.presentFormatPanel() }
        backgroundColor = theme.backgroundColor
        textContainerInset = UIEdgeInsets(top: 16, left: 16, bottom: 24, right: 16)
        // 只设 textContainerInset 不会扩大可滚动范围，最后一行会被键盘上的工具条压住。
        // 同步补齐 contentInset.bottom，给文末留出可上滚的余量。
        contentInset.bottom = textContainerInset.bottom
        applyTheme()
        addGestureRecognizer(checklistTapGesture)
        accessibilityLabel = localization.editorLabel
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: YQEditorTextView, _) in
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
            // 宽度变化不再全篇枚举附件：TextKit 2 为可见 fragment 重新询问 attachmentBounds，
            // 随后合并一次可见视口对账即可同步兜底层与缩略图目标尺寸。
            scheduleImageReconciliation()
        }
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else {
            imageVerificationWorkItem?.cancel()
            imageVerificationWorkItem = nil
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

    public func setDocument(_ attributedString: NSAttributedString) {
        let previousSelection = selectedRange
        isSyncing = true
        session.setDocument(attributedString)
        selectedRange = clamp(previousSelection)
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
        guard markedTextRange == nil else { return }
        let selection = selectedRange

        switch command {
        case .insertImage:
            onInsertImageRequest?()
            return
        case .undo:
            activeUndoManager?.undo()
            refreshToolbarState()
            return
        case .redo:
            activeUndoManager?.redo()
            refreshToolbarState()
            return
        case .setTextStyle, .setList, .indent:
            break
        case .toggleEmphasis(let emphasis):
            // 无选区（仅光标）时直接切换 typingAttributes，支持“先点格式再打字”，不产生空撤销记录。
            if selection.length == 0 {
                let active = YQParagraphEditing.emphases(in: typingAttributes).contains(emphasis)
                typingAttributes = YQParagraphEditing.applying(
                    emphasis,
                    enabled: !active,
                    to: typingAttributes,
                    theme: theme
                )
                refreshToolbarState()
                return
            }
        case .setTextColor(let color):
            if selection.length == 0 {
                var updated = typingAttributes
                updated[.foregroundColor] = color ?? theme.textColor
                typingAttributes = updated
                refreshToolbarState()
                return
            }
        }

        performInPlaceSessionEdit(restoringSelection: selection) {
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
            case .insertImage, .undo, .redo:
                break
            }
        }
        recordUndo(beforeSelection: selection, actionName: undoActionName(for: command))
        notifyChange()
        refreshToolbarState()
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
        guard markedTextRange == nil else { return }
        let selection = selectedRange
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
        selectedRange = NSRange(location: min(caret, textStorage.length), length: 0)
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
        let paragraphLocation = min(selection.location, max(textStorage.length - 1, 0))
        let style = session.style(at: paragraphLocation)
        state.textStyle = style.textStyle
        state.listKind = style.listKind
        state.indentLevel = style.indentLevel
        // 无选区时以 typingAttributes 作为唯一真相源，确保“先点粗体再打字”按钮立即高亮。
        if selection.length > 0 {
            state.emphases = emphases(in: selection)
        } else {
            state.emphases = YQParagraphEditing.emphases(in: typingAttributes)
        }
        state.canUndo = activeUndoManager?.canUndo ?? false
        state.canRedo = activeUndoManager?.canRedo ?? false
        toolbar.update(state: state)
        if currentState != state {
            currentState = state
            onStateChange?(state)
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
        guard !isSyncing, markedTextRange == nil else { return }
        isSyncing = true
        body()
        if let selection {
            selectedRange = clamp(selection)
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
        guard let onTextChange else { return }
        onTextChange(document)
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
            YQTextAttribute.paragraphStyle: style.encoded
        ]

        if textStorage.length > 0 {
            let paragraph = YQParagraphEditing.paragraphRange(in: textStorage, at: selection.location)
            // 优先从段落内继承真实的 NSParagraphStyle（如共享的编号列表 NSTextList）。
            let styleProbe = min(paragraph.location, textStorage.length - 1)
            let paragraphAttrs = textStorage.attributes(at: styleProbe, effectiveRange: nil)
            if let paragraphStyle = paragraphAttrs[.paragraphStyle] {
                attributes[.paragraphStyle] = paragraphStyle
            }
            if let encoded = paragraphAttrs[YQTextAttribute.paragraphStyle] {
                attributes[YQTextAttribute.paragraphStyle] = encoded
            }

            // 探测参考字符的行内样式：优先取光标前一个组成字符序列，跳过附件与清单圆点前缀。
            if let inlineProbe = inlineAttributeProbeLocation(for: selection, in: paragraph) {
                let existing = textStorage.attributes(at: inlineProbe, effectiveRange: nil)
                if existing[.attachment] == nil {
                    if let existingFont = existing[.font] as? UIFont {
                        let traits = existingFont.fontDescriptor.symbolicTraits.intersection([.traitBold, .traitItalic])
                        if !traits.isEmpty,
                           let descriptor = baseFont.fontDescriptor.withSymbolicTraits(traits) {
                            baseFont = UIFont(descriptor: descriptor, size: baseFont.pointSize)
                            attributes[.font] = baseFont
                        }
                    }
                    if let underline = existing[.underlineStyle] as? Int, underline != 0 {
                        attributes[.underlineStyle] = underline
                    }
                    // 清单勾选派生的删除线不能漏进 typingAttributes，仅继承用户手写删除线。
                    if existing[YQTextAttribute.checklistStrike] == nil,
                       let strike = existing[.strikethroughStyle] as? Int,
                       strike != 0 {
                        attributes[.strikethroughStyle] = strike
                    }
                    if let highlight = existing[.backgroundColor] {
                        attributes[.backgroundColor] = highlight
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
        typingAttributes = attributes
    }

    /// 定位用于推导 `typingAttributes` 的参考字符索引：
    /// 优先取光标前一个完整字符（按组成字符序列防切分 Emoji 代理对），回退到段落正文首字符。
    private func inlineAttributeProbeLocation(for selection: NSRange, in paragraph: NSRange) -> Int? {
        guard textStorage.length > 0 else { return nil }
        let string = textStorage.string as NSString
        let markerLength = YQParagraphEditing.checklistMarkerLength(in: textStorage, paragraph: paragraph)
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

    private func presentFormatPanel() {
        guard let presenter = presentingController else { return }
        let panel = makeOrGetFormatPanel()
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
        cachedFormatPanel?.dismiss(animated: false) { [weak self] in self?.becomeFirstResponder() }
    }

    /// 面板可见时把光标处状态推回去，样式条与粗体/斜体按钮才会显示当前值。
    private func pushPanelState(force: Bool = false) {
        let panel: TextFormattingPanel
        if force {
            panel = makeOrGetFormatPanel()
        } else if let existing = cachedFormatPanel,
                  existing.viewController.presentingViewController != nil {
            panel = existing
        } else {
            return
        }

        let selection = selectedRange
        var descriptor: UITextFormattingViewController.FormattingDescriptor
        let currentEmphases: Set<YQParagraphEditing.Emphasis>
        if selection.length > 0 {
            let safeSelection = clamp(selection)
            descriptor = UITextFormattingViewController.FormattingDescriptor(string: textStorage, range: safeSelection)
            currentEmphases = emphases(in: safeSelection)
        } else {
            descriptor = UITextFormattingViewController.FormattingDescriptor(attributes: typingAttributes)
            currentEmphases = YQParagraphEditing.emphases(in: typingAttributes)
        }
        // 样式来自我们自己的段落模型，系统自己推断不出来。
        descriptor.formattingStyleKey = session.style(at: min(selection.location, max(textStorage.length - 1, 0))).textStyle.rawValue
        panel.update(descriptor: descriptor, emphases: currentEmphases)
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
        case .setTextStyle(let style): localization.name(for: style)
        case .setList(let kind): localization.name(for: kind)
        case .toggleEmphasis(let emphasis): localization.name(for: emphasis)
        case .setTextColor: localization.format
        case .indent(let delta): delta >= 0 ? localization.indent : localization.outdent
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
            EditorLogger.editor.warning("撤销范围超出当前文档长度，已安全裁剪（range=\(NSStringFromRange(snapshot.range), privacy: .public), length=\(self.textStorage.length)）")
        }
        isSyncing = true
        session.replace(snapshot.range, with: snapshot.text)
        selectedRange = clamp(snapshot.selection)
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
        toolbar.localization = localization
        invalidateFormatPanelIfNotPresented()
    }

    private func applyTheme(previous: YQEditorTheme? = nil) {
        backgroundColor = theme.backgroundColor
        tintColor = theme.tintColor
        toolbar.selectionTintColor = theme.tintColor
        session.theme = theme
        invalidateFormatPanelIfNotPresented()
        if textStorage.length == 0 {
            typingAttributes[.foregroundColor] = theme.textColor
        } else if !isSyncing {
            reapplyThemeAttributes(previous: previous)
        }
        refreshToolbarState()
    }

    /// 换肤后重刷既有文本：文字颜色、字号与清单圆点都依赖主题，全部在单次存储事务中原地完成。
    private func reapplyThemeAttributes(previous: YQEditorTheme?) {
        guard markedTextRange == nil, textStorage.length > 0 else { return }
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
            let paragraph = YQParagraphEditing.paragraphRange(in: textStorage, at: range.location)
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
            x: fragment.layoutFragmentFrame.minX + textContainerInset.left,
            y: fragment.layoutFragmentFrame.minY + textContainerInset.top,
            width: displayBounds.width,
            height: displayBounds.height
        )
        if imageView.superview == nil {
            EditorLogger.image.debug("触发图片视图兜底挂载（id=\(attachment.content.id.uuidString, privacy: .public)）")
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
        gesture.delegate = gestureDelegateProxy
        return gesture
    }

    /// 精确判断触点是否落在清单圆点的实际渲染热区内（防点击行尾空白处误勾选）。
    func checklistMarkerLocation(at point: CGPoint) -> Int? {
        guard textStorage.length > 0, let position = closestPosition(to: point) else { return nil }
        let index = offset(from: beginningOfDocument, to: position)
        let candidates = [index, index - 1].filter { $0 >= 0 && $0 < textStorage.length }
        for candidate in candidates {
            guard textStorage.attribute(.attachment, at: candidate, effectiveRange: nil) is ChecklistAttachment else {
                continue
            }
            guard let start = self.position(from: beginningOfDocument, offset: candidate),
                  let end = self.position(from: start, offset: 1),
                  let range = textRange(from: start, to: end) else { continue }
            var rect = firstRect(for: range)
            if rect.isNull || rect.isInfinite || rect.width <= 0 || rect.height <= 0 {
                rect = caretRect(for: start)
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
        return checklistMarkerLocation(at: touch.location(in: self)) != nil
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard markedTextRange == nil, textStorage.length > 0 else { return }
        guard let markerIndex = checklistMarkerLocation(at: gesture.location(in: self)) else { return }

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

    // MARK: - 内部代理事件处理（由 TextViewDelegateProxy 驱动）

    func handleDidBeginEditing() {
        // 点回正文即收起格式面板，不让它挡着键盘。
        if let panel = cachedFormatPanel, panel.viewController.presentingViewController != nil {
            panel.dismiss()
        }
        onFocusChange?(true)
    }

    func handleDidEndEditing() {
        onFocusChange?(false)
    }

    func handleDidChange() {
        guard !isSyncing else { return }
        // 跨段删除或粘贴后执行轻量清单结构自愈，避免圆点与段落样式脱节。
        if textStorage.length > 0 {
            let selection = selectedRange
            isSyncing = true
            let repaired = session.repairChecklistIntegrity(in: selection)
            if repaired {
                selectedRange = clamp(selection)
            }
            isSyncing = false
        }
        // `session` 直接共享 `textStorage`，用户输入后无需再做任何全量同步拷贝。
        scheduleImageReconciliation()
        notifyChange()
        refreshToolbarState()
    }

    func handleDidChangeSelection() {
        guard !isSyncing else { return }
        // 光标落入清单前缀（圆点前或圆点与制表符之间）时自动矫正到正文起点。
        if selectedRange.length == 0, textStorage.length > 0 {
            let paragraph = YQParagraphEditing.paragraphRange(in: textStorage, at: selectedRange.location)
            let markerLength = YQParagraphEditing.checklistMarkerLength(in: textStorage, paragraph: paragraph)
            if markerLength > 0,
               selectedRange.location >= paragraph.location,
               selectedRange.location < paragraph.location + markerLength {
                let targetLocation = min(paragraph.location + markerLength, textStorage.length)
                if selectedRange.location != targetLocation {
                    isSyncing = true
                    selectedRange = NSRange(location: targetLocation, length: 0)
                    isSyncing = false
                }
            }
        }
        updateTypingAttributes()
        refreshToolbarState()
    }

    func handleScrollViewDidEndDragging(willDecelerate decelerate: Bool) {
        if !decelerate {
            scheduleImageReconciliation()
        }
    }

    func handleScrollViewDidEndDecelerating() {
        scheduleImageReconciliation()
    }

    func handleScrollViewDidEndScrollingAnimation() {
        scheduleImageReconciliation()
    }

    func handleScrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !scrollView.isTracking, !scrollView.isDecelerating else { return }
        scheduleImageReconciliation()
    }

    /// 图片的单击查看走系统文本项主操作；返回 `nil` 表示 SDK 不接管，交由外部代理或默认动作处理。
    func handlePrimaryAction(for textItem: UITextItem) -> UIAction? {
        guard case .textAttachment(let attachment) = textItem.content,
              let imageAttachment = attachment as? ImageAttachment,
              onImageTap != nil else { return nil }
        return UIAction { [weak self] _ in self?.handleImageTap(imageAttachment) }
    }

    /// 图片点击的可测执行路径：只把原图数据源句柄交给宿主，不移动选区、不改文档。
    @discardableResult
    func handleImageTap(_ attachment: ImageAttachment) -> Bool {
        guard onImageTap != nil else { return false }
        onImageTap?(attachment.content)
        return true
    }

    func handleShouldChangeText(in range: NSRange, replacementText text: String) -> Bool {
        guard markedTextRange == nil, !isSyncing else { return true }

        // 1. 回车换行与列表延续 / 空项退出 / 标题回落正文。
        if text == "\n" {
            var caret = range.location
            performInPlaceSessionEdit {
                caret = session.insertNewline(at: range)
                selectedRange = NSRange(location: min(caret, textStorage.length), length: 0)
            }
            recordUndo(beforeSelection: range, actionName: localization.format)
            notifyChange()
            refreshToolbarState()
            return false
        }

        // 2. 清单行首退格：优雅退出清单、移除圆点与制表符并保留正文文字。
        if text.isEmpty, range.length > 0, textStorage.length > 0 {
            let paragraph = YQParagraphEditing.paragraphRange(in: textStorage, at: range.location)
            let markerLength = YQParagraphEditing.checklistMarkerLength(in: textStorage, paragraph: paragraph)
            if markerLength > 0,
               range.location >= paragraph.location,
               NSMaxRange(range) <= paragraph.location + markerLength {
                let selectionBefore = selectedRange
                var caret = paragraph.location
                performInPlaceSessionEdit {
                    caret = session.exitChecklist(in: range)
                    selectedRange = NSRange(location: min(caret, textStorage.length), length: 0)
                }
                recordUndo(beforeSelection: selectionBefore, actionName: localization.checklist)
                notifyChange()
                refreshToolbarState()
                return false
            }
        }

        // 3. 阻止在清单圆点前直接插入文字：把输入点矫正到正文起点。
        if !text.isEmpty, range.length == 0, textStorage.length > 0 {
            let paragraph = YQParagraphEditing.paragraphRange(in: textStorage, at: range.location)
            let markerLength = YQParagraphEditing.checklistMarkerLength(in: textStorage, paragraph: paragraph)
            if markerLength > 0,
               range.location >= paragraph.location,
               range.location < paragraph.location + markerLength {
                let targetLocation = min(paragraph.location + markerLength, textStorage.length)
                isSyncing = true
                selectedRange = NSRange(location: targetLocation, length: 0)
                isSyncing = false
                updateTypingAttributes()
                insertText(text)
                return false
            }
        }

        return true
    }

    // MARK: - Dynamic Type

    private func handleContentSizeCategoryChange() {
        session.contentSizeCategory = traitCollection.preferredContentSizeCategory
        invalidateFormatPanelIfNotPresented()
        guard markedTextRange == nil, textStorage.length > 0 else {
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

// MARK: - 内部代理转发器（保护 SDK 逻辑不被外部 delegate 覆盖）

private final class WeakTextViewDelegateBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var storage: (any UITextViewDelegate)?

    var value: (any UITextViewDelegate)? {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

/// 隔离 `UITextViewDelegate` 与 `UIScrollViewDelegate`：
/// SDK 优先处理回车、清单退格、同步、图片点击与可见视口对账，再将所有事件安全转发给外部代理；
/// SDK 未实现的代理方法由 `forwardingTarget(for:)` 零开销透传。
@MainActor
final class TextViewDelegateProxy: NSObject, UITextViewDelegate {
    weak var owner: YQEditorTextView?
    private let externalBox = WeakTextViewDelegateBox()

    var externalDelegate: (any UITextViewDelegate)? {
        get { externalBox.value }
        set { externalBox.value = newValue }
    }

    nonisolated override func responds(to aSelector: Selector!) -> Bool {
        if super.responds(to: aSelector) { return true }
        return externalBox.value?.responds(to: aSelector) ?? false
    }

    nonisolated override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if super.responds(to: aSelector) { return self }
        if let external = externalBox.value, external.responds(to: aSelector) {
            return external
        }
        return super.forwardingTarget(for: aSelector)
    }

    func textViewDidBeginEditing(_ textView: UITextView) {
        owner?.handleDidBeginEditing()
        externalDelegate?.textViewDidBeginEditing?(textView)
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        owner?.handleDidEndEditing()
        externalDelegate?.textViewDidEndEditing?(textView)
    }

    func textViewDidChange(_ textView: UITextView) {
        owner?.handleDidChange()
        externalDelegate?.textViewDidChange?(textView)
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        owner?.handleDidChangeSelection()
        externalDelegate?.textViewDidChangeSelection?(textView)
    }

    func textView(
        _ textView: UITextView,
        shouldChangeTextIn range: NSRange,
        replacementText text: String
    ) -> Bool {
        if let owner, !owner.handleShouldChangeText(in: range, replacementText: text) {
            return false
        }
        return externalDelegate?.textView?(textView, shouldChangeTextIn: range, replacementText: text) ?? true
    }

    func textView(
        _ textView: UITextView,
        primaryActionFor textItem: UITextItem,
        defaultAction: UIAction
    ) -> UIAction? {
        if let owner, let action = owner.handlePrimaryAction(for: textItem) {
            return action
        }
        if let external = externalDelegate,
           let handler = external.textView(_:primaryActionFor:defaultAction:) {
            return handler(textView, textItem, defaultAction)
        }
        return defaultAction
    }

    func scrollViewDidEndDragging(
        _ scrollView: UIScrollView,
        willDecelerate decelerate: Bool
    ) {
        owner?.handleScrollViewDidEndDragging(willDecelerate: decelerate)
        externalDelegate?.scrollViewDidEndDragging?(scrollView, willDecelerate: decelerate)
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        owner?.handleScrollViewDidEndDecelerating()
        externalDelegate?.scrollViewDidEndDecelerating?(scrollView)
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        owner?.handleScrollViewDidEndScrollingAnimation()
        externalDelegate?.scrollViewDidEndScrollingAnimation?(scrollView)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        owner?.handleScrollViewDidScroll(scrollView)
        externalDelegate?.scrollViewDidScroll?(scrollView)
    }
}

/// 隔离清单圆点点击手势代理，避免 `YQEditorTextView` 对外暴露 `UIGestureRecognizerDelegate`。
@MainActor
private final class ChecklistGestureDelegateProxy: NSObject, UIGestureRecognizerDelegate {
    weak var owner: YQEditorTextView?

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        owner?.shouldChecklistGestureReceive(gestureRecognizer, touch: touch) ?? true
    }
}
