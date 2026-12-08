import UIKit

/// 键盘上方的格式工具条：系统 `UIToolbar`，玻璃背景与圆角由 iOS 26 提供。
///
/// 内容是一个 `UIBarButtonItem(customView:)` 里的横向按钮行：只有这样所有按钮才会合并成
/// 一整条胶囊（参考图的样子）。用多个独立 `UIBarButtonItem` 时，系统会给每个按钮各发一块
/// 玻璃，变成一堆圆球；`fixedSpace` 撑宽又会把它们挤进「•••」溢出菜单。条目多于一屏时靠
/// 行内的 `UIScrollView` 横滑，系统工具条自己只会做溢出菜单，不会做滚动。
@MainActor
final class FormatToolbar: UIToolbar {
    var onCommand: ((EditorCommand) -> Void)?
    /// 「格式」按钮只上报点击：格式面板由持有编辑器的宿主视图呈现。
    var onShowFormatPanel: (() -> Void)?
    /// 选中态着色，跟随主题（系统面板的样式条 / 粗体也是这个金色）。
    var selectionTintColor: UIColor = EditorTheme.notes.tintColor

    /// 参考图里胶囊左右各留 7pt；单格里图标 22pt，中心间距约 74pt。
    private static let horizontalInset: CGFloat = 7
    private static let cellWidth: CGFloat = 74
    /// 玻璃胶囊贴着 `UIBarButtonItem` 的 customView 画，所以胶囊高度 = 容器高度（实测玻璃再内缩 1pt/边）。
    /// 参考图胶囊 ≈50pt、离键盘 5–6pt。实测多出来的高度全落在胶囊**下方**（上方只留 ~1.7pt），
    /// 加上键盘顶部自己让出的 ~2pt，所以 3pt padding（总高 56）量出来才等于参考图的 5–6pt。
    fileprivate static let capsuleHeight: CGFloat = 50
    private static let verticalPadding: CGFloat = 2
    fileprivate static let barHeight = capsuleHeight + 2 * verticalPadding

    private let container = ToolbarContainer()
    private let scrollView = UIScrollView()
    private let row = UIStackView()
    private var buttons: [ToolbarItem: UIButton] = [:]

    private static let emphasisOf: [ToolbarItem: ParagraphEditing.Emphasis] = [
        .bold: .bold,
        .italic: .italic,
        .underline: .underline,
        .strikethrough: .strikethrough,
        .highlight: .highlight
    ]

    init(items: [ToolbarItem] = ToolbarItem.allCases) {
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
            row.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor)
        ])
        // 条目少时铺满一屏，多时被后面每条的最小宽度顶开 → 横向滚动。
        let fill = row.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor)
        fill.priority = .defaultLow
        fill.isActive = true

        let group = UIBarButtonItem(customView: container)
        group.sharesBackground = true
        self.items = [group]
        setItems(items)
        sizeToFit()
    }

    required init?(coder: NSCoder) {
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

    func setItems(_ items: [ToolbarItem]) {
        row.arrangedSubviews.forEach { $0.removeFromSuperview() }
        buttons.removeAll()
        for item in items {
            let button = makeButton(for: item)
            buttons[item] = button
            row.addArrangedSubview(button)
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.cellWidth).isActive = true
        }
        scrollView.setContentOffset(.zero, animated: false)
    }

    func update(state: EditorState) {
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
        buttons[.undo]?.isEnabled = state.canUndo
        buttons[.redo]?.isEnabled = state.canRedo
    }

    private func makeButton(for item: ToolbarItem) -> UIButton {
        let button = UIButton(type: .system)
        button.tintColor = .label
        button.accessibilityLabel = EditorStrings.label(for: item)
        switch item {
        case .format:
            button.setTitle(EditorStrings.format, for: .normal)
            button.setTitleColor(.label, for: .normal)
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
        case .bold, .italic, .underline, .strikethrough, .highlight:
            button.setImage(UIImage(systemName: Self.symbol(for: item)), for: .normal)
            guard let emphasis = Self.emphasisOf[item] else { return button }
            button.addAction(UIAction { [weak self] _ in self?.onCommand?(.toggleEmphasis(emphasis)) }, for: .touchUpInside)
        }
        return button
    }

    private static func symbol(for item: ToolbarItem) -> String {
        switch item {
        case .bold: "bold"
        case .italic: "italic"
        case .underline: "underline"
        case .strikethrough: "strikethrough"
        case .highlight: "highlighter"
        default: "questionmark"
        }
    }

    private func makeListsMenu() -> UIMenu {
        let kinds: [(ParagraphStyle.ListKind, String)] = [
            (.bulleted, EditorStrings.bulleted),
            (.dashed, EditorStrings.dashed),
            (.numbered, EditorStrings.numbered),
            (.none, EditorStrings.noList)
        ]
        return UIMenu(children: kinds.map { kind, title in
            UIAction(title: title) { [weak self] _ in self?.onCommand?(.setList(kind)) }
        })
    }

    @objc private func handleShowFormatPanel() { onShowFormatPanel?() }
    @objc private func handleChecklist() { onCommand?(.setList(.checklist)) }
}

/// customView 的宽度只能靠 `intrinsicContentSize` 报给工具条。
private final class ToolbarContainer: UIView {
    var preferredWidth: CGFloat = 0

    override var intrinsicContentSize: CGSize {
        CGSize(width: preferredWidth, height: FormatToolbar.capsuleHeight)
    }
}
