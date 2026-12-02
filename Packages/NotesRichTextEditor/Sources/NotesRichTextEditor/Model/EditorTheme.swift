import UIKit

/// 主题：所有颜色、字号、间距的集中配置点，便于 SDK 使用者换肤。
public struct EditorTheme: Sendable {
    public var backgroundColor: UIColor
    public var textColor: UIColor
    public var secondaryTextColor: UIColor
    public var tintColor: UIColor
    public var highlightColor: UIColor
    public var checklistUncheckedColor: UIColor
    public var listIndentPerLevel: CGFloat
    public var listMarkerGap: CGFloat
    public var defaultImageWidthRatio: CGFloat
    public var maxImagePixelDimension: CGFloat

    public init(
        backgroundColor: UIColor = .systemBackground,
        textColor: UIColor = .label,
        secondaryTextColor: UIColor = .secondaryLabel,
        tintColor: UIColor = .systemYellow,
        highlightColor: UIColor = UIColor.systemYellow.withAlphaComponent(0.35),
        checklistUncheckedColor: UIColor = .tertiaryLabel,
        listIndentPerLevel: CGFloat = 22,
        listMarkerGap: CGFloat = 24,
        defaultImageWidthRatio: CGFloat = 0.7,
        maxImagePixelDimension: CGFloat = 2048
    ) {
        self.backgroundColor = backgroundColor
        self.textColor = textColor
        self.secondaryTextColor = secondaryTextColor
        self.tintColor = tintColor
        self.highlightColor = highlightColor
        self.checklistUncheckedColor = checklistUncheckedColor
        self.listIndentPerLevel = listIndentPerLevel
        self.listMarkerGap = listMarkerGap
        self.defaultImageWidthRatio = defaultImageWidthRatio
        self.maxImagePixelDimension = maxImagePixelDimension
    }

    /// 与系统备忘录接近的默认主题。
    public static let notes = EditorTheme()

    public func font(for textStyle: ParagraphStyle.TextStyle, contentSizeCategory: UIContentSizeCategory) -> UIFont {
        let traits = UITraitCollection(preferredContentSizeCategory: contentSizeCategory)
        let (size, weight, textStyleForMetrics): (CGFloat, UIFont.Weight, UIFont.TextStyle)
        switch textStyle {
        case .title:
            (size, weight, textStyleForMetrics) = (28, .semibold, .title1)
        case .heading:
            (size, weight, textStyleForMetrics) = (22, .semibold, .title2)
        case .subheading:
            (size, weight, textStyleForMetrics) = (17, .semibold, .headline)
        case .body:
            (size, weight, textStyleForMetrics) = (17, .regular, .body)
        case .monospaced:
            let base = UIFontMetrics(forTextStyle: .body).scaledFont(
                for: .monospacedSystemFont(ofSize: 17, weight: .regular),
                compatibleWith: traits
            )
            return base
        }
        let base = UIFont.systemFont(ofSize: size, weight: weight)
        return UIFontMetrics(forTextStyle: textStyleForMetrics).scaledFont(for: base, compatibleWith: traits)
    }
}
