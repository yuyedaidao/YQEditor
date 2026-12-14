import UIKit

/// 系统格式面板：外观、分组、样式条全部交给 `UITextFormattingViewController`（iOS 18+）。
/// 本类型只做三件事 —— 组装配置、把系统变更翻译成 `YQEditorCommand`、把编辑器状态推回面板。
@MainActor
final class TextFormattingPanel: NSObject, UITextFormattingViewController.Delegate, UISheetPresentationControllerDelegate {
    static let defaultHeight: CGFloat = 300

    var onCommand: ((YQEditorCommand) -> Void)?
    /// 点击面板关闭按钮时回调，由宿主收起 Sheet 并恢复键盘。
    var onFinish: (() -> Void)?
    /// 用户手势下拉收起 Sheet 完成后回调，由宿主还原键盘与底部避让留白。
    var onDidDismiss: (() -> Void)?

    let viewController: UITextFormattingViewController
    private(set) var presentedHeight: CGFloat = defaultHeight

    /// 光标处的强调状态，供 `bold(Bool)` 这类「目标态」变更判断是否需要真正翻转。
    private var emphases: Set<YQParagraphEditing.Emphasis> = []
    /// 光标处当前的荧光笔配色，供 `.highlight(...)` 判断是否需要切换或清除。
    private var highlightColor: YQHighlightColor?
    private let defaultHighlightColor: YQHighlightColor

    init(
        theme: YQEditorTheme,
        contentSizeCategory: UIContentSizeCategory,
        localization: YQEditorLocalization = .system
    ) {
        defaultHighlightColor = theme.defaultHighlightColor
        viewController = UITextFormattingViewController(
            configuration: Self.makeConfiguration(
                theme: theme,
                contentSizeCategory: contentSizeCategory,
                localization: localization
            )
        )
        super.init()
        viewController.delegate = self
        // 选中态（样式条、B I U S、高亮）跟着主题走，默认是 App 的 tintColor。
        viewController.view.tintColor = theme.tintColor
    }

    /// 贴底非模态呈现：圆角卡片 + 无 grabber + 背景正文可继续交互与滚动。
    /// 附带生命周期守卫，防止快速连点或在过渡动画期间重复 `present` 触发崩溃。
    func present(
        from presenter: UIViewController,
        height: CGFloat = defaultHeight,
        completion: (() -> Void)? = nil
    ) {
        guard viewController.presentingViewController == nil,
              !viewController.isBeingPresented,
              presenter.presentedViewController == nil,
              !presenter.isBeingDismissed else { return }
        presentedHeight = height
        viewController.modalPresentationStyle = .pageSheet
        if let sheet = viewController.sheetPresentationController {
            let detent = UISheetPresentationController.Detent.custom(identifier: .init("formatPanel")) { _ in height }
            sheet.detents = [detent]
            sheet.prefersGrabberVisible = false
            sheet.largestUndimmedDetentIdentifier = detent.identifier
            sheet.prefersEdgeAttachedInCompactHeight = true
            sheet.delegate = self
        }
        presenter.present(viewController, animated: true, completion: completion)
    }

    func updateTintColor(_ color: UIColor) {
        viewController.view.tintColor = color
    }

    func dismiss(animated: Bool = true, completion: (() -> Void)? = nil) {
        viewController.dismiss(animated: animated, completion: completion)
    }

    /// 推当前状态进面板；面板未呈现时不要调用。
    func update(
        descriptor: UITextFormattingViewController.FormattingDescriptor,
        emphases: Set<YQParagraphEditing.Emphasis>,
        highlightColor: YQHighlightColor? = nil
    ) {
        self.emphases = emphases
        self.highlightColor = highlightColor
        viewController.formattingDescriptor = descriptor
    }

    // MARK: - 配置

    private static func makeConfiguration(
        theme: YQEditorTheme,
        contentSizeCategory _: UIContentSizeCategory,
        localization: YQEditorLocalization
    ) -> UITextFormattingViewController.Configuration {
        typealias Component = UITextFormattingViewController.Component
        // 紧凑三行排布：第 1 行样式条；第 2 行 B I U S + 荧光笔五色选择器（对齐备忘录）；
        // 第 3 行列表 + 缩进 + 文字颜色（保留独立改字色能力）。
        let configuration = UITextFormattingViewController.Configuration(groups: [
            .init(components: [Component(componentKey: .formattingStyles, preferredSize: .regular)]),
            .init(components: [
                Component(componentKey: .fontAttributes, preferredSize: .large),
                Component(componentKey: .highlightPicker, preferredSize: .small),
            ]),
            .init(components: [
                Component(componentKey: .listStyles, preferredSize: .regular),
                Component(componentKey: .textIndentation, preferredSize: .small),
                Component(componentKey: .textColor, preferredSize: .mini),
            ]),
        ])
        configuration.formattingStyles = YQParagraphStyle.TextStyle.allCases.map { style in
            UITextFormattingViewController.FormattingStyle(
                styleKey: style.rawValue,
                title: LocalizedStringResource(stringLiteral: localization.name(for: style)),
                attributes: [
                    // 只能是原始字体：系统面板会对它二次缩放，传 scaledFont 会崩。
                    .font: theme.unscaledFont(for: style),
                    .foregroundColor: theme.textColor,
                ]
            )
        }
        return configuration
    }

    // MARK: - 系统变更 → 命令

    func textFormattingViewController(
        _: UITextFormattingViewController,
        didChangeValue changeValue: UITextFormattingViewController.ChangeValue
    ) {
        guard let command = command(for: changeValue) else { return }
        onCommand?(command)
    }

    func textFormattingDidFinish(_: UITextFormattingViewController) {
        onFinish?()
    }

    func presentationControllerDidDismiss(_: UIPresentationController) {
        onDidDismiss?()
    }

    /// 内部可见：`ChangeValue` 在测试里可构造，翻译逻辑必须能被直接断言。
    func command(for changeValue: UITextFormattingViewController.ChangeValue) -> YQEditorCommand? {
        switch changeValue {
        case let .formattingStyle(key):
            Self.command(forStyleKey: key)
        case let .textList(list):
            .setList(Self.listKind(for: list))
        case let .textColor(color):
            .setTextColor(color)
        case .increaseIndentation:
            .indent(1)
        case .decreaseIndentation:
            .indent(-1)
        case let .bold(isOn):
            Self.emphasisCommand(.bold, enabled: isOn, current: emphases.contains(.bold))
        case let .italic(isOn):
            Self.emphasisCommand(.italic, enabled: isOn, current: emphases.contains(.italic))
        case let .underline(isOn):
            Self.emphasisCommand(.underline, enabled: isOn, current: emphases.contains(.underline))
        case let .strikethrough(isOn):
            Self.emphasisCommand(.strikethrough, enabled: isOn, current: emphases.contains(.strikethrough))
        case let .highlight(highlight):
            Self.highlightCommand(
                current: highlightColor,
                target: highlight,
                defaultColor: defaultHighlightColor
            )
        case .undefined, .font, .fontSize, .increaseFontSize, .decreaseFontSize,
             .textAlignment, .lineHeightPointSize:
            // 字号与对齐由段落样式决定，不接受面板直接改。
            nil
        @unknown default:
            nil
        }
    }
}

// MARK: - 纯映射（不依赖 UIKit 运行时状态，便于单测）

extension TextFormattingPanel {
    static func command(forStyleKey key: String) -> YQEditorCommand? {
        YQParagraphStyle.TextStyle(rawValue: key).map(YQEditorCommand.setTextStyle)
    }

    static func listKind(for list: UITextFormattingViewController.TextList?) -> YQParagraphStyle.ListKind {
        switch list {
        case .disc?: .bulleted
        case .hyphen?: .dashed
        case .decimal?: .numbered
        default: .none
        }
    }

    static func emphasisCommand(
        _ emphasis: YQParagraphEditing.Emphasis,
        enabled: Bool,
        current: Bool
    ) -> YQEditorCommand? {
        enabled == current ? nil : .toggleEmphasis(emphasis)
    }

    static func highlightCommand(
        current: YQHighlightColor?,
        target: UITextFormattingViewController.Highlight?,
        defaultColor: YQHighlightColor = .purple
    ) -> YQEditorCommand? {
        let targetColor = target.flatMap {
            YQHighlightColor(formattingHighlight: $0, defaultColor: defaultColor)
        }
        return targetColor == current ? nil : .setHighlight(targetColor)
    }
}
