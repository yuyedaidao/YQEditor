import UIKit

/// 键盘上方的格式工具条，状态与当前选区联动。
@MainActor
final class FormatToolbar: UIInputView {
    var onCommand: ((EditorCommand) -> Void)?

    private let scrollView = UIScrollView()
    private let stack = UIStackView()
    private var styleButton: UIButton!
    private var emphasisButtons: [ParagraphEditing.Emphasis: UIButton] = [:]
    private var undoButton: UIButton!
    private var redoButton: UIButton!
    private var outdentButton: UIButton!

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: 48), inputViewStyle: .keyboard)
        allowsSelfSizing = true
        translatesAutoresizingMaskIntoConstraints = false

        scrollView.showsHorizontalScrollIndicator = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)

        stack.axis = .horizontal
        stack.spacing = 2
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
            stack.heightAnchor.constraint(equalTo: scrollView.heightAnchor),
            heightAnchor.constraint(equalToConstant: 48)
        ])

        buildControls()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func buildControls() {
        styleButton = makeButton(
            symbol: "textformat",
            label: EditorStrings.format,
            action: nil
        )
        styleButton.showsMenuAsPrimaryAction = true
        styleButton.accessibilityLabel = EditorStrings.format
        stack.addArrangedSubview(styleButton)
        stack.addArrangedSubview(makeSeparator())

        for emphasis in ParagraphEditing.Emphasis.allCases {
            let button = makeButton(
                symbol: Self.symbol(for: emphasis),
                label: EditorStrings.name(for: emphasis),
                action: #selector(handleEmphasis(_:))
            )
            button.tag = ParagraphEditing.Emphasis.allCases.firstIndex(of: emphasis) ?? 0
            button.accessibilityLabel = EditorStrings.name(for: emphasis)
            emphasisButtons[emphasis] = button
            stack.addArrangedSubview(button)
        }

        stack.addArrangedSubview(makeSeparator())

        outdentButton = makeButton(
            symbol: "decrease.indent",
            label: EditorStrings.outdent,
            action: #selector(handleOutdent)
        )
        stack.addArrangedSubview(outdentButton)

        let indentButton = makeButton(
            symbol: "increase.indent",
            label: EditorStrings.indent,
            action: #selector(handleIndent)
        )
        stack.addArrangedSubview(indentButton)

        stack.addArrangedSubview(makeSeparator())

        let imageButton = makeButton(
            symbol: "photo",
            label: EditorStrings.insertImage,
            action: #selector(handleInsertImage)
        )
        stack.addArrangedSubview(imageButton)

        stack.addArrangedSubview(makeSeparator())

        undoButton = makeButton(
            symbol: "arrow.uturn.backward",
            label: EditorStrings.undo,
            action: #selector(handleUndo)
        )
        stack.addArrangedSubview(undoButton)

        redoButton = makeButton(
            symbol: "arrow.uturn.forward",
            label: EditorStrings.redo,
            action: #selector(handleRedo)
        )
        stack.addArrangedSubview(redoButton)
    }

    private func makeButton(symbol: String, label: String, action: Selector?) -> UIButton {
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: symbol)
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 16)
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 8)
        let button = UIButton(configuration: configuration)
        button.tintColor = .label
        button.accessibilityLabel = label
        if let action {
            button.addTarget(self, action: action, for: .touchUpInside)
        }
        button.translatesAutoresizingMaskIntoConstraints = false
        button.widthAnchor.constraint(greaterThanOrEqualToConstant: 34).isActive = true
        return button
    }

    private func makeSeparator() -> UIView {
        let view = UIView()
        view.backgroundColor = .separator
        view.translatesAutoresizingMaskIntoConstraints = false
        view.widthAnchor.constraint(equalToConstant: 1).isActive = true
        view.heightAnchor.constraint(equalToConstant: 22).isActive = true
        return view
    }

    private static func symbol(for emphasis: ParagraphEditing.Emphasis) -> String {
        switch emphasis {
        case .bold: "bold"
        case .italic: "italic"
        case .underline: "underline"
        case .strikethrough: "strikethrough"
        case .highlight: "highlighter"
        }
    }

    func update(state: EditorState) {
        styleButton.menu = makeMenu(state: state)
        for (emphasis, button) in emphasisButtons {
            let isOn = state.emphases.contains(emphasis)
            button.configuration?.baseBackgroundColor = isOn ? UIColor.systemYellow.withAlphaComponent(0.35) : .clear
            button.accessibilityTraits = isOn ? [.button, .selected] : [.button]
        }
        undoButton.isEnabled = state.canUndo
        redoButton.isEnabled = state.canRedo
        outdentButton.isEnabled = state.indentLevel > 0
    }

    private func makeMenu(state: EditorState) -> UIMenu {
        let styles = ParagraphStyle.TextStyle.allCases.map { textStyle in
            UIAction(
                title: EditorStrings.name(for: textStyle),
                state: state.textStyle == textStyle ? .on : .off
            ) { [weak self] _ in
                self?.onCommand?(.setTextStyle(textStyle))
            }
        }
        let lists = ParagraphStyle.ListKind.allCases
            .filter { $0 != .none }
            .map { listKind in
                UIAction(
                    title: EditorStrings.name(for: listKind),
                    state: state.listKind == listKind ? .on : .off
                ) { [weak self] _ in
                    self?.onCommand?(.setList(listKind))
                }
            }
        return UIMenu(
            title: EditorStrings.format,
            children: [
                UIMenu(title: EditorStrings.format, options: .displayInline, children: styles),
                UIMenu(title: EditorStrings.format, options: .displayInline, children: lists)
            ]
        )
    }

    @objc private func handleEmphasis(_ sender: UIButton) {
        let all = ParagraphEditing.Emphasis.allCases
        guard sender.tag < all.count else { return }
        onCommand?(.toggleEmphasis(all[sender.tag]))
    }

    @objc private func handleIndent() { onCommand?(.indent(1)) }
    @objc private func handleOutdent() { onCommand?(.indent(-1)) }
    @objc private func handleInsertImage() { onCommand?(.insertImage) }
    @objc private func handleUndo() { onCommand?(.undo) }
    @objc private func handleRedo() { onCommand?(.redo) }
}
