import UIKit

/// 主题：所有颜色、字号、间距的集中配置点，便于 SDK 使用者换肤。
public struct EditorTheme: Sendable, Equatable {
    public var backgroundColor: UIColor
    public var textColor: UIColor
    public var secondaryTextColor: UIColor
    public var tintColor: UIColor
    public var highlightColor: UIColor
    public var checklistUncheckedColor: UIColor
    public var listIndentPerLevel: CGFloat
    public var listMarkerGap: CGFloat
    /// 编辑器内缩略图的最长边像素上限。原图不受此值影响。
    public var maxImageThumbnailPixelDimension: CGFloat
    /// 保留的兼容配置。编辑器不再用它压缩原图；原图会完整存档，显示图由缩略图上限控制。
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
        maxImageThumbnailPixelDimension: CGFloat = 1024,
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
        self.maxImageThumbnailPixelDimension = maxImageThumbnailPixelDimension
        self.maxImagePixelDimension = maxImagePixelDimension
    }

    /// 与系统备忘录接近的默认主题。
    public static let notes = EditorTheme()

    /// 未经 Dynamic Type 缩放的基准字体。
    ///
    /// 系统格式面板（`UITextFormattingViewController`）会对 `FormattingStyle` 里的预览字体
    /// 自己再跑一次 `UIFontMetrics`；`scaledFont(for:)` 的产物带 textStyle 属性，二次缩放会抛
    /// NSException 让 App 直接 abort，所以面板预览必须用这里的原始字体。
    public func unscaledFont(for textStyle: ParagraphStyle.TextStyle) -> UIFont {
        switch textStyle {
        case .title: .systemFont(ofSize: 28, weight: .semibold)
        case .heading: .systemFont(ofSize: 22, weight: .semibold)
        case .subheading: .systemFont(ofSize: 17, weight: .semibold)
        case .body: .systemFont(ofSize: 17, weight: .regular)
        case .monospaced: .monospacedSystemFont(ofSize: 17, weight: .regular)
        }
    }

    public func font(for textStyle: ParagraphStyle.TextStyle, contentSizeCategory: UIContentSizeCategory) -> UIFont {
        let traits = UITraitCollection(preferredContentSizeCategory: contentSizeCategory)
        let metrics = UIFontMetrics(forTextStyle: textStyleForMetrics(textStyle))
        return metrics.scaledFont(for: unscaledFont(for: textStyle), compatibleWith: traits)
    }

    private func textStyleForMetrics(_ textStyle: ParagraphStyle.TextStyle) -> UIFont.TextStyle {
        switch textStyle {
        case .title: .title1
        case .heading: .title2
        case .subheading: .headline
        case .body, .monospaced: .body
        }
    }
}
