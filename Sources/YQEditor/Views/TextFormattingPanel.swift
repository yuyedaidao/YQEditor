import UIKit

/// 系统格式面板：外观、分组、样式条全部交给 `UITextFormattingViewController`（iOS 18+）。
/// 本类型只做三件事 —— 组装配置、把系统变更翻译成 `YQEditorCommand`、把编辑器状态推回面板。
@MainActor
final class TextFormattingPanel: NSObject, UITextFormattingViewController.Delegate {
    var onCommand: ((YQEditorCommand) -> Void)?
    /// 面板自行收起（关闭按钮 / 下滑）时回调，宿主据此恢复键盘。
    var onFinish: (() -> Void)?

    let viewController: UITextFormattingViewController

    /// 光标处的强调状态，供 `bold(Bool)` 这类「目标态」变更判断是否需要真正翻转。
    private var emphases: Set<YQParagraphEditing.Emphasis> = []

    init(
        theme: YQEditorTheme,
        contentSizeCategory: UIContentSizeCategory,
        localization: YQEditorLocalization = .system
    ) {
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

    /// 贴底呈现：圆角卡片 + 无 grabber + 背景正文不压黑。
    /// 附带生命周期守卫，防止快速连点或在过渡动画期间重复 `present` 触发崩溃。
    func present(from presenter: UIViewController, height: CGFloat = 300) {
        guard viewController.presentingViewController == nil,
              !viewController.isBeingPresented,
              presenter.presentedViewController == nil,
              !presenter.isBeingDismissed else { return }
        viewController.modalPresentationStyle = .pageSheet
        if let sheet = viewController.sheetPresentationController {
            let detent = UISheetPresentationController.Detent.custom(identifier: .init("formatPanel")) { _ in height }
            sheet.detents = [detent]
            sheet.prefersGrabberVisible = false
            sheet.largestUndimmedDetentIdentifier = detent.identifier
            sheet.prefersEdgeAttachedInCompactHeight = true
        }
        presenter.present(viewController, animated: true)
    }

    func updateTintColor(_ color: UIColor) {
        viewController.view.tintColor = color
    }

    func dismiss(animated: Bool = true, completion: (() -> Void)? = nil) {
        viewController.dismiss(animated: animated, completion: completion)
    }

    /// 推当前状态进面板；面板未呈现时不要调用。
    func update(descriptor: UITextFormattingViewController.FormattingDescriptor, emphases: Set<YQParagraphEditing.Emphasis>) {
        self.emphases = emphases
        viewController.formattingDescriptor = descriptor
    }

    // MARK: - 配置

    private static func makeConfiguration(
        theme: YQEditorTheme,
        contentSizeCategory: UIContentSizeCategory,
        localization: YQEditorLocalization
    ) -> UITextFormattingViewController.Configuration {
        typealias Component = UITextFormattingViewController.Component
        let configuration = UITextFormattingViewController.Configuration(groups: [
            .init(components: [Component(componentKey: .formattingStyles, preferredSize: .regular)]),
            .init(components: [
                Component(componentKey: .fontAttributes, preferredSize: .regular),
                Component(componentKey: .textColor, preferredSize: .regular)
            ]),
            .init(components: [
                Component(componentKey: .listStyles, preferredSize: .regular),
                Component(componentKey: .textIndentation, preferredSize: .regular)
            ]),
            .init(components: [Component(componentKey: .highlight, preferredSize: .regular)])
        ])
        configuration.formattingStyles = YQParagraphStyle.TextStyle.allCases.map { style in
            UITextFormattingViewController.FormattingStyle(
                styleKey: style.rawValue,
                title: LocalizedStringResource(stringLiteral: localization.name(for: style)),
                attributes: [
                    // 只能是原始字体：系统面板会对它二次缩放，传 scaledFont 会崩。
                    .font: theme.unscaledFont(for: style),
                    .foregroundColor: theme.textColor
                ]
            )
        }
        return configuration
    }

    // MARK: - 系统变更 → 命令

    func textFormattingViewController(
        _ viewController: UITextFormattingViewController,
        didChangeValue changeValue: UITextFormattingViewController.ChangeValue
    ) {
        guard let command = command(for: changeValue) else { return }
        onCommand?(command)
    }

    func textFormattingDidFinish(_ viewController: UITextFormattingViewController) {
        onFinish?()
    }

    /// 内部可见：`ChangeValue` 在测试里可构造，翻译逻辑必须能被直接断言。
    func command(for changeValue: UITextFormattingViewController.ChangeValue) -> YQEditorCommand? {
        switch changeValue {
        case .formattingStyle(let key):
            Self.command(forStyleKey: key)
        case .textList(let list):
            .setList(Self.listKind(for: list))
        case .textColor(let color):
            .setTextColor(color)
        case .increaseIndentation:
            .indent(1)
        case .decreaseIndentation:
            .indent(-1)
        case .bold(let isOn):
            Self.emphasisCommand(.bold, enabled: isOn, current: emphases.contains(.bold))
        case .italic(let isOn):
            Self.emphasisCommand(.italic, enabled: isOn, current: emphases.contains(.italic))
        case .underline(let isOn):
            Self.emphasisCommand(.underline, enabled: isOn, current: emphases.contains(.underline))
        case .strikethrough(let isOn):
            Self.emphasisCommand(.strikethrough, enabled: isOn, current: emphases.contains(.strikethrough))
        case .highlight(let highlight):
            Self.highlightCommand(active: emphases.contains(.highlight), target: highlight)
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
        active: Bool,
        target: UITextFormattingViewController.Highlight?
    ) -> YQEditorCommand? {
        (target != nil) == active ? nil : .toggleEmphasis(.highlight)
    }
}
