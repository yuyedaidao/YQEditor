import UIKit

/// 键盘上方的格式工具条：系统 `UIToolbar`。
///
/// iOS 26+ 使用 `sharesBackground = true` 由系统渲染整条液态玻璃胶囊；
/// iOS 18–25 自动降级为带系统毛玻璃材质与柔和描边的圆角胶囊，保持与备忘录一致的视觉层次。
@MainActor
final class FormatToolbar: UIToolbar {
    var onCommand: ((YQEditorCommand) -> Void)?
    /// 「格式」按钮只上报点击：格式面板由持有编辑器的宿主视图呈现。
    var onShowFormatPanel: (() -> Void)?
    /// 选中态着色，跟随主题（系统面板的样式条 / 粗体也是这个金色）。
    var selectionTintColor: UIColor = YQEditorTheme.notes.tintColor
    /// 工具条文案与无障碍名称；运行时切换会自动重建按钮与菜单并恢复高亮状态。
    var localization: YQEditorLocalization {
        didSet {
            guard localization != oldValue else { return }
            rebuildButtons()
        }
    }

    /// 参考图里胶囊左右各留 7pt；单格里图标 22pt，中心间距约 74pt。
    private static let horizontalInset: CGFloat = 7
    private static let cellWidth: CGFloat = 74
    fileprivate static let capsuleHeight: CGFloat = 50
    private static let verticalPadding: CGFloat = 2
    fileprivate static let barHeight = capsuleHeight + 2 * verticalPadding

    private let container = ToolbarContainer()
    private let scrollView = UIScrollView()
    private let row = UIStackView()
    private var buttons: [YQEditorToolbarItem: UIButton] = [:]
    private var currentItems: [YQEditorToolbarItem] = []
    private var lastState = YQEditorState()

    /// 仅供模块内单测校验可见列表菜单的实时同步触发时机。
    var onListsMenuDidSync: ((YQParagraphStyle.ListKind) -> Void)?
    /// 仅供模块内单测校验可见荧光笔菜单的实时同步触发时机。
    var onHighlightMenuDidSync: ((YQHighlightColor?) -> Void)?

    private static let listsMenuIdentifier = UIMenu.Identifier("com.yq.editor.toolbar.lists")
    private static let listsNoneSectionIdentifier = UIMenu.Identifier("com.yq.editor.toolbar.lists.noneSection")
    private static let listsKindsSectionIdentifier = UIMenu.Identifier("com.yq.editor.toolbar.lists.kindsSection")
    private static let highlightMenuIdentifier = UIMenu.Identifier("com.yq.editor.toolbar.highlight")
    private static let highlightNoneSectionIdentifier = UIMenu.Identifier("com.yq.editor.toolbar.highlight.noneSection")
    private static let highlightColorsSectionIdentifier = UIMenu.Identifier("com.yq.editor.toolbar.highlight.colorsSection")

    /// 仅供模块内单测校验去重后的实际按钮条目顺序。
    var displayedItems: [YQEditorToolbarItem] {
        currentItems
    }

    private static let emphasisOf: [YQEditorToolbarItem: YQParagraphEditing.Emphasis] = [
        .bold: .bold,
        .italic: .italic,
        .underline: .underline,
        .strikethrough: .strikethrough,
    ]

    init(
        items: [YQEditorToolbarItem] = YQEditorToolbarItem.allCases,
        localization: YQEditorLocalization = .system
    ) {
        self.localization = localization
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: Self.barHeight))
        autoresizingMask = .flexibleWidth

        scrollView.showsHorizontalScrollIndicator = false
        scrollView.addSubview(row)
        row.translatesAutoresizingMaskIntoConstraints = false
        row.axis = .horizontal
        row.distribution = .fillEqually
        container.addSubview(scrollView)
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: container.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            row.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            row.topAnchor.constraint(equalTo: scrollView.frameLayoutGuide.topAnchor),
            row.bottomAnchor.constraint(equalTo: scrollView.frameLayoutGuide.bottomAnchor),
            row.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
        ])
        // 条目少时铺满一屏，多时被后面每条的最小宽度顶开 → 横向滚动。
        let fill = row.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor)
        fill.priority = .defaultLow
        fill.isActive = true

        let group = UIBarButtonItem(customView: container)
        if #available(iOS 26.0, *) {
            group.sharesBackground = true
        } else {
            // iOS 18–25 降级：隐藏 UIToolbar 原生底色，由容器自绘系统毛玻璃圆角胶囊。
            let transparentAppearance = UIToolbarAppearance()
            transparentAppearance.configureWithTransparentBackground()
            standardAppearance = transparentAppearance
            scrollEdgeAppearance = transparentAppearance
            container.enableLegacyCapsuleChrome()
        }
        self.items = [group]
        setItems(items)
        sizeToFit()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 胶囊宽度只认 customView 的 `intrinsicContentSize`，并且要随工具条宽度（横竖屏）更新。
    override func layoutSubviews() {
        let target = max(bounds.width - 2 * Self.horizontalInset, 0)
        if abs(container.preferredWidth - target) > 0.5 {
            container.preferredWidth = target
            container.invalidateIntrinsicContentSize()
        }
        super.layoutSubviews()
    }

    /// accessory 高度由这里决定（系统取 intrinsicContentSize / sizeThatFits 中的较大者，两边都报同一值）。
    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: Self.barHeight)
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        CGSize(width: size.width, height: Self.barHeight)
    }

    /// 设置工具条按钮；自动保序去重，避免重复条目覆盖字典导致旧按钮选中态失灵。
    func setItems(_ items: [YQEditorToolbarItem]) {
        var seen: Set<YQEditorToolbarItem> = []
        var deduplicated: [YQEditorToolbarItem] = []
        for item in items {
            if seen.insert(item).inserted {
                deduplicated.append(item)
            } else {
                EditorLogger.editor.debug("FormatToolbar 忽略重复条目：\(item.rawValue, privacy: .public)")
            }
        }
        currentItems = deduplicated
        rebuildButtons()
    }

    private func rebuildButtons() {
        row.arrangedSubviews.forEach { $0.removeFromSuperview() }
        buttons.removeAll()
        for item in currentItems {
            let button = makeButton(for: item)
            buttons[item] = button
            row.addArrangedSubview(button)
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.cellWidth).isActive = true
        }
        scrollView.setContentOffset(.zero, animated: false)
        update(state: lastState)
    }

    func update(state: YQEditorState) {
        let previousListKind = lastState.listKind
        let previousHighlightColor = lastState.highlightColor
        lastState = state
        // 不用 `isSelected` 表选中态：iOS 26 会给工具条上的选中按钮铺一块实心色块，
        // 而参考图只是图标本身变金色，所以只改 tintColor。
        for (item, button) in buttons {
            if let emphasis = Self.emphasisOf[item] {
                button.tintColor = state.emphases.contains(emphasis) ? selectionTintColor : .label
            }
        }
        buttons[.checklist]?.tintColor = state.listKind == .checklist ? selectionTintColor : .label
        let usesMarker = state.listKind != .none && state.listKind != .checklist
        buttons[.lists]?.tintColor = usesMarker ? selectionTintColor : .label
        buttons[.highlight]?.tintColor = state.highlightColor?.swatchColor ?? .label
        buttons[.undo]?.isEnabled = state.canUndo
        buttons[.redo]?.isEnabled = state.canRedo
        if previousListKind != state.listKind {
            syncVisibleListsMenu(for: state.listKind)
        }
        if previousHighlightColor != state.highlightColor {
            syncVisibleHighlightMenu(for: state.highlightColor)
        }
    }

    private func makeButton(for item: YQEditorToolbarItem) -> UIButton {
        let button = UIButton(type: .system)
        button.tintColor = .label
        button.accessibilityLabel = localization.label(for: item)
        switch item {
        case .format:
            button.setTitle(localization.format, for: .normal)
            button.setTitleColor(.label, for: .normal)
            button.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
            button.addTarget(self, action: #selector(handleShowFormatPanel), for: .touchUpInside)
        case .lists:
            button.setImage(UIImage(systemName: "list.bullet"), for: .normal)
            button.menu = makeListsMenu()
            button.showsMenuAsPrimaryAction = true
        case .checklist:
            button.setImage(UIImage(systemName: "checklist"), for: .normal)
            button.addTarget(self, action: #selector(handleChecklist), for: .touchUpInside)
        case .indentDecrease, .indentIncrease:
            button.setImage(UIImage(systemName: item == .indentDecrease ? "decrease.indent" : "increase.indent"), for: .normal)
            let delta = item == .indentDecrease ? -1 : 1
            button.addAction(UIAction { [weak self] _ in self?.onCommand?(.indent(delta)) }, for: .touchUpInside)
        case .insertImage:
            button.setImage(UIImage(systemName: "photo"), for: .normal)
            button.addAction(UIAction { [weak self] _ in self?.onCommand?(.insertImage) }, for: .touchUpInside)
        case .undo:
            button.setImage(UIImage(systemName: "arrow.uturn.backward"), for: .normal)
            button.addAction(UIAction { [weak self] _ in self?.onCommand?(.undo) }, for: .touchUpInside)
        case .redo:
            button.setImage(UIImage(systemName: "arrow.uturn.forward"), for: .normal)
            button.addAction(UIAction { [weak self] _ in self?.onCommand?(.redo) }, for: .touchUpInside)
        case .highlight:
            button.setImage(UIImage(systemName: "highlighter"), for: .normal)
            button.menu = makeHighlightMenu()
            button.showsMenuAsPrimaryAction = true
        case .bold, .italic, .underline, .strikethrough:
            button.setImage(UIImage(systemName: Self.symbol(for: item)), for: .normal)
            guard let emphasis = Self.emphasisOf[item] else { return button }
            button.addAction(UIAction { [weak self] _ in self?.onCommand?(.toggleEmphasis(emphasis)) }, for: .touchUpInside)
        }
        return button
    }

    private static func symbol(for item: YQEditorToolbarItem) -> String {
        switch item {
        case .bold: "bold"
        case .italic: "italic"
        case .underline: "underline"
        case .strikethrough: "strikethrough"
        case .highlight: "highlighter"
        default: "questionmark"
        }
    }

    func makeListsMenu() -> UIMenu {
        UIMenu(
            title: "",
            identifier: Self.listsMenuIdentifier,
            children: [
                UIDeferredMenuElement.uncached { [weak self] completion in
                    guard let self else {
                        completion([])
                        return
                    }
                    completion(self.makeListsMenuElements(for: self.lastState.listKind))
                },
            ]
        )
    }

    /// 构建已求值的具体列表菜单（与 `makeListsMenu()` 共享同一根标识符），
    /// 供 `updateVisibleMenu` 在菜单展开期间零闪烁原位替换。
    func makeResolvedListsMenu(for activeKind: YQParagraphStyle.ListKind) -> UIMenu {
        UIMenu(
            title: "",
            identifier: Self.listsMenuIdentifier,
            children: makeListsMenuElements(for: activeKind)
        )
    }

    /// 当光标段落列表样式变化时，原位刷新当前已展开在屏幕上的列表菜单。
    private func syncVisibleListsMenu(for activeKind: YQParagraphStyle.ListKind) {
        guard let listButton = buttons[.lists] else { return }
        listButton.contextMenuInteraction?.updateVisibleMenu { [weak self] currentMenu in
            guard let self else { return currentMenu }
            EditorLogger.editor.debug(
                "实时刷新已展开列表菜单（listKind=\(activeKind.rawValue, privacy: .public)）"
            )
            return self.makeResolvedListsMenu(for: activeKind)
        }
        onListsMenuDidSync?(activeKind)
    }

    private static func listActionIdentifier(for kind: YQParagraphStyle.ListKind) -> UIAction.Identifier {
        UIAction.Identifier("com.yq.editor.toolbar.lists.\(kind.rawValue)")
    }

    /// 构建列表弹出菜单元素：
    /// - 仅在当前段落已处于项目符号/短划线/编号列表时，在顶部显示独立「无」分组与分隔线；
    /// - 每个列表项附带 SF Symbol 图标与动态选中对勾；点击已勾选的当前列表项保持不变。
    func makeListsMenuElements(for activeKind: YQParagraphStyle.ListKind) -> [UIMenuElement] {
        var sections: [UIMenuElement] = []
        let hasActiveMarkerList = activeKind == .bulleted || activeKind == .dashed || activeKind == .numbered

        if hasActiveMarkerList {
            let clearAction = UIAction(
                title: localization.noList,
                identifier: Self.listActionIdentifier(for: .none),
                state: .off
            ) { [weak self] _ in
                self?.onCommand?(.setList(.none))
            }
            sections.append(
                UIMenu(
                    title: "",
                    identifier: Self.listsNoneSectionIdentifier,
                    options: .displayInline,
                    children: [clearAction]
                )
            )
        }

        let items: [(YQParagraphStyle.ListKind, String, String)] = [
            (.bulleted, localization.bulleted, "list.bullet"),
            (.dashed, localization.dashed, "list.dash"),
            (.numbered, localization.numbered, "list.number"),
        ]
        let listActions = items.map { kind, title, symbolName in
            UIAction(
                title: title,
                image: UIImage(systemName: symbolName),
                identifier: Self.listActionIdentifier(for: kind),
                state: activeKind == kind ? .on : .off
            ) { [weak self] _ in
                guard let self else { return }
                // 点击已勾选的当前列表项保持不变，取消列表请点击顶部「无」。
                guard self.lastState.listKind != kind else { return }
                self.onCommand?(.setList(kind))
            }
        }
        sections.append(
            UIMenu(
                title: "",
                identifier: Self.listsKindsSectionIdentifier,
                options: .displayInline,
                children: listActions
            )
        )
        return sections
    }

    func makeHighlightMenu() -> UIMenu {
        UIMenu(
            title: "",
            identifier: Self.highlightMenuIdentifier,
            children: [
                UIDeferredMenuElement.uncached { [weak self] completion in
                    guard let self else {
                        completion([])
                        return
                    }
                    completion(self.makeHighlightMenuElements(for: self.lastState.highlightColor))
                },
            ]
        )
    }

    /// 构建已求值的具体荧光笔五色菜单（与 `makeHighlightMenu()` 共享同一根标识符），
    /// 供 `updateVisibleMenu` 在菜单展开期间零闪烁原位替换。
    func makeResolvedHighlightMenu(for activeColor: YQHighlightColor?) -> UIMenu {
        UIMenu(
            title: "",
            identifier: Self.highlightMenuIdentifier,
            children: makeHighlightMenuElements(for: activeColor)
        )
    }

    /// 当光标/选区荧光笔颜色变化时，原位刷新当前已展开在屏幕上的荧光笔菜单。
    private func syncVisibleHighlightMenu(for activeColor: YQHighlightColor?) {
        guard let highlightButton = buttons[.highlight] else { return }
        highlightButton.contextMenuInteraction?.updateVisibleMenu { [weak self] currentMenu in
            guard let self else { return currentMenu }
            EditorLogger.editor.debug(
                "实时刷新已展开荧光笔菜单（highlight=\(activeColor?.rawValue ?? "none", privacy: .public)）"
            )
            return self.makeResolvedHighlightMenu(for: activeColor)
        }
        onHighlightMenuDidSync?(activeColor)
    }

    private static func highlightActionIdentifier(for color: YQHighlightColor?) -> UIAction.Identifier {
        UIAction.Identifier("com.yq.editor.toolbar.highlight.\(color?.rawValue ?? "none")")
    }

    private static func swatchImage(for color: YQHighlightColor) -> UIImage? {
        let config = UIImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        return UIImage(systemName: "circle.fill", withConfiguration: config)?
            .withTintColor(color.swatchColor, renderingMode: .alwaysOriginal)
    }

    /// 构建五色荧光笔菜单元素：
    /// - 仅在当前已启用荧光笔时于顶部显示独立「无」分组与分隔线；
    /// - 下方依次为 紫/粉/橙/薄荷/蓝 彩色圆点与动态选中对勾；点击已勾选颜色保持不变。
    func makeHighlightMenuElements(for activeColor: YQHighlightColor?) -> [UIMenuElement] {
        var sections: [UIMenuElement] = []
        if activeColor != nil {
            let clearAction = UIAction(
                title: localization.noList,
                identifier: Self.highlightActionIdentifier(for: nil),
                state: .off
            ) { [weak self] _ in
                self?.onCommand?(.setHighlight(nil))
            }
            sections.append(
                UIMenu(
                    title: "",
                    identifier: Self.highlightNoneSectionIdentifier,
                    options: .displayInline,
                    children: [clearAction]
                )
            )
        }

        let colorActions = YQHighlightColor.allCases.map { color in
            UIAction(
                title: localization.name(for: color),
                image: Self.swatchImage(for: color),
                identifier: Self.highlightActionIdentifier(for: color),
                state: activeColor == color ? .on : .off
            ) { [weak self] _ in
                guard let self else { return }
                // 点击已勾选的当前荧光笔颜色保持不变，清除请点击顶部「无」。
                guard self.lastState.highlightColor != color else { return }
                self.onCommand?(.setHighlight(color))
            }
        }
        sections.append(
            UIMenu(
                title: "",
                identifier: Self.highlightColorsSectionIdentifier,
                options: .displayInline,
                children: colorActions
            )
        )
        return sections
    }

    @objc private func handleShowFormatPanel() {
        onShowFormatPanel?()
    }

    @objc private func handleChecklist() {
        onCommand?(.setList(.checklist))
    }
}

/// customView 的宽度只能靠 `intrinsicContentSize` 报给工具条。
private final class ToolbarContainer: UIView {
    var preferredWidth: CGFloat = 0
    private var legacyBackdropView: UIVisualEffectView?

    override var intrinsicContentSize: CGSize {
        CGSize(width: preferredWidth, height: FormatToolbar.capsuleHeight)
    }

    /// iOS 18–25 降级胶囊底色：圆角毛玻璃 + 柔和边框。
    func enableLegacyCapsuleChrome() {
        guard legacyBackdropView == nil else { return }
        let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
        blur.translatesAutoresizingMaskIntoConstraints = false
        blur.layer.cornerRadius = FormatToolbar.capsuleHeight / 2
        blur.clipsToBounds = true
        blur.layer.borderWidth = 0.5
        blur.layer.borderColor = UIColor.separator.withAlphaComponent(0.35).cgColor
        insertSubview(blur, at: 0)
        NSLayoutConstraint.activate([
            blur.leadingAnchor.constraint(equalTo: leadingAnchor),
            blur.trailingAnchor.constraint(equalTo: trailingAnchor),
            blur.topAnchor.constraint(equalTo: topAnchor),
            blur.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        legacyBackdropView = blur
    }
}
