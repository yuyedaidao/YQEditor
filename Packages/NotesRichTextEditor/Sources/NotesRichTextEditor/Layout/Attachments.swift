@preconcurrency import UIKit

/// 图片降采样：插入前统一压缩，避免大图撑爆内存与 RTFD 体积。
public enum ImageDownsampler {
    public static func downsampledImage(_ image: UIImage, maxPixelDimension: CGFloat) -> UIImage {
        let pixelSize = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let longest = max(pixelSize.width, pixelSize.height)
        guard longest > maxPixelDimension, longest > 0 else { return image }

        let ratio = maxPixelDimension / longest
        let target = CGSize(width: floor(pixelSize.width * ratio), height: floor(pixelSize.height * ratio))
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
}

/// 图片附件与选区的对应关系：手柄显隐只取决于附件字符范围，与图片像素尺寸无关。
enum ImageSelection {
    /// 在文本里定位附件占用的字符范围。
    /// shortcut: 全量枚举 O(n)，单篇文档图片数量很少，够用；附件数量上千时再建索引。
    static func range(of attachment: NSTextAttachment, in text: NSAttributedString) -> NSRange? {
        var found: NSRange?
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, range, stop in
            guard let current = value as? NSTextAttachment, current === attachment else { return }
            found = range
            stop.pointee = true
        }
        return found
    }

    /// 选区与附件字符范围相交即视为选中；零长光标落在附件字符内也算（与点选图片一致）。
    static func isActive(attachment: NSRange?, selection: NSRange) -> Bool {
        guard let attachment else { return false }
        let probe = selection.length > 0 ? selection : NSRange(location: selection.location, length: 1)
        return NSIntersectionRange(attachment, probe).length > 0
    }
}

/// 清单圆点：行首可点击的附件，勾选状态由段落样式驱动，载入时统一重建。
public final class ChecklistAttachment: NSTextAttachment {
    public let state: ParagraphStyle.ChecklistState

    public init(state: ParagraphStyle.ChecklistState, theme: EditorTheme) {
        self.state = state
        super.init(data: nil, ofType: nil)
        let symbolName = state == .checked ? "checkmark.circle.fill" : "circle"
        let color = state == .checked ? theme.tintColor : theme.checklistUncheckedColor
        let configuration = UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        image = UIImage(systemName: symbolName, withConfiguration: configuration)?
            .withTintColor(color, renderingMode: .alwaysOriginal)
        bounds = CGRect(x: 0, y: -3, width: 22, height: 22)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// 图片附件：内容以 PNG 存放在附件里，随 RTFD 打包。
public final class ImageAttachment: NSTextAttachment {
    /// 像素内容。同时写进 `NSTextAttachment.image`，让 TextKit 自己画：
    /// 走 `NSTextAttachmentViewProvider` 时，TextKit 2 会把滚出视口的附件视图丢弃且不再重建，
    /// 表现为"滚动后图片变白、只占空间"。PNG 仍在 contents 里，RTFD 照常打包。
    public let bitmap: UIImage

    public init(image: UIImage, displayWidth: CGFloat, pngData: Data) {
        self.bitmap = image
        super.init(data: pngData, ofType: "public.png")
        self.image = image
        let ratio = image.size.height / max(image.size.width, 1)
        bounds = CGRect(x: 0, y: 0, width: displayWidth, height: displayWidth * ratio)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

}

/// 图片缩放浮层：贴在图片上方的四个角点手柄，不承载图片本身（图片由 TextKit 原生绘制）。
/// 作为 text view 的子视图，跟着滚动走，不需要同步 contentOffset。
@MainActor
final class ImageResizeOverlay: UIView {
    /// 拖拽中：只改宽度做实时预览。
    var onWidthChange: ((CGFloat) -> Void)?
    /// 拖拽结束：把起始宽度交回去登记撤销。
    var onWidthCommit: ((_ from: CGFloat, _ to: CGFloat) -> Void)?

    private var handles: [UIView] = []
    private var panStartWidth: CGFloat = 0

    private static let handleSize: CGFloat = 16
    private static let minimumWidthRatio: CGFloat = 0.15

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        layer.borderWidth = 1
        layer.borderColor = UIColor.systemGray3.cgColor
        for index in 0..<4 {
            let handle = UIView()
            handle.backgroundColor = .white
            handle.layer.borderWidth = 1
            handle.layer.borderColor = UIColor.systemGray3.cgColor
            handle.layer.cornerRadius = Self.handleSize / 2
            handle.tag = index
            handle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:))))
            addSubview(handle)
            handles.append(handle)
        }
        isHidden = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 只有手柄接手势，其余区域放行给下面的文本视图，否则从图片上起手就滚不动。
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = Self.handleSize
        let positions: [CGPoint] = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: bounds.width, y: 0),
            CGPoint(x: 0, y: bounds.height),
            CGPoint(x: bounds.width, y: bounds.height)
        ]
        for (index, handle) in handles.enumerated() {
            handle.frame = CGRect(
                x: positions[index].x - size / 2,
                y: positions[index].y - size / 2,
                width: size,
                height: size
            )
        }
    }

    /// 让宽度跟随拖拽距离；手柄 tag 决定方向（左列减小、右列增大）。
    func width(for translation: CGFloat, from startWidth: CGFloat, in containerWidth: CGFloat, handleTag: Int) -> CGFloat {
        let sign: CGFloat = (handleTag == 0 || handleTag == 2) ? -1 : 1
        let minimumWidth = containerWidth * Self.minimumWidthRatio
        return min(max(startWidth + translation * sign, minimumWidth), containerWidth)
    }

    func beginPan() {
        panStartWidth = bounds.width
    }

    var startedWidth: CGFloat { panStartWidth }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard let handle = gesture.view else { return }
        switch gesture.state {
        case .began:
            beginPan()
        case .changed, .ended:
            let translation = gesture.translation(in: superview).x
            let containerWidth = superview?.bounds.width ?? bounds.width
            let width = self.width(
                for: translation,
                from: panStartWidth,
                in: containerWidth,
                handleTag: handle.tag
            )
            onWidthChange?(width)
            if gesture.state == .ended {
                onWidthCommit?(panStartWidth, width)
            }
        default:
            break
        }
    }
}
