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

    public static func downsampledData(from data: Data, maxPixelDimension: CGFloat) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelDimension
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage).pngData()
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
    public init(image: UIImage, displayWidth: CGFloat, pngData: Data) {
        super.init(data: pngData, ofType: "public.png")
        self.image = image
        let ratio = image.size.height / max(image.size.width, 1)
        bounds = CGRect(x: 0, y: 0, width: displayWidth, height: displayWidth * ratio)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// 可拖拽角点等比缩放的图片视图，由 TextKit 2 的 view provider 承载。
final class ResizableImageView: UIView {
    private weak var attachment: NSTextAttachment?
    private let imageView = UIImageView()
    private var handles: [UIView] = []
    private var isActive = false
    private var panStartWidth: CGFloat = 0

    private static let handleSize: CGFloat = 16
    private static let minimumWidthRatio: CGFloat = 0.15

    init(attachment: NSTextAttachment) {
        self.attachment = attachment
        super.init(frame: CGRect(origin: .zero, size: attachment.bounds.size))
        backgroundColor = .clear

        imageView.image = attachment.image
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = false
        imageView.layer.cornerRadius = 6
        imageView.layer.masksToBounds = true
        addSubview(imageView)

        for index in 0..<4 {
            let handle = UIView()
            handle.backgroundColor = .white
            handle.layer.borderWidth = 1
            handle.layer.borderColor = UIColor.systemGray3.cgColor
            handle.layer.cornerRadius = Self.handleSize / 2
            handle.isHidden = true
            handle.tag = index
            handle.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:))))
            addSubview(handle)
            handles.append(handle)
        }

        let tap = UITapGestureRecognizer(target: self, action: #selector(selectSelf))
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame = bounds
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
        refreshSelectionState()
    }

    private var enclosingTextView: UITextView? {
        var responder: UIResponder? = next
        while let current = responder {
            if let textView = current as? UITextView { return textView }
            responder = current.next
        }
        return nil
    }

    /// 手柄只在图片所在段落被选中（光标落在其中）时出现。
    func refreshSelectionState() {
        guard let textView = enclosingTextView else { return }
        let selected = textView.selectedRange
        let paragraphLength = max(attachment?.image?.size.height ?? 0, 1)
        let activeRange = NSRange(
            location: max(selected.location - 1, 0),
            length: max(selected.length, 1)
        )
        isActive = selected.length > 0
            ? NSIntersectionRange(activeRange, NSRange(location: 0, length: Int(paragraphLength))).length > 0
            : true
        for handle in handles { handle.isHidden = !isActive }
    }

    @objc private func selectSelf() {
        guard let textView = enclosingTextView else { return }
        textView.becomeFirstResponder()
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard let attachment, let handle = gesture.view else { return }
        switch gesture.state {
        case .began:
            panStartWidth = attachment.bounds.width
        case .changed, .ended:
            let translation = gesture.translation(in: self).x
            let sign: CGFloat = (handle.tag == 0 || handle.tag == 2) ? -1 : 1
            let ratio = max(attachment.image?.size.height ?? 1, 1) / max(attachment.image?.size.width ?? 1, 1)
            let containerWidth = superview?.bounds.width ?? bounds.width
            let minimumWidth = containerWidth * Self.minimumWidthRatio
            let width = min(max(panStartWidth + translation * sign, minimumWidth), containerWidth)
            attachment.bounds = CGRect(x: 0, y: 0, width: width, height: width * ratio)
            invalidateAllLayout()
            if gesture.state == .ended, let undoManager = enclosingTextView?.undoManager {
                undoManager.registerUndo(
                    withTarget: self,
                    selector: #selector(applyImageWidth(_:)),
                    object: NSNumber(value: Double(panStartWidth))
                )
            }
        default:
            break
        }
    }

    private func invalidateAllLayout() {
        guard let layoutManager = enclosingTextView?.textLayoutManager,
              let contents = layoutManager.textContentManager else { return }
        layoutManager.invalidateLayout(for: contents.documentRange)
    }

    private func setImageWidth(_ width: CGFloat) {
        guard let attachment else { return }
        let ratio = max(attachment.image?.size.height ?? 1, 1) / max(attachment.image?.size.width ?? 1, 1)
        attachment.bounds = CGRect(x: 0, y: 0, width: width, height: width * ratio)
        invalidateAllLayout()
    }

    /// 撤销/重做共用：换回旧宽度，并把当前宽度注册为反向操作。
    @objc private func applyImageWidth(_ width: NSNumber) {
        let current = bounds.width
        setImageWidth(CGFloat(truncating: width))
        enclosingTextView?.undoManager?.registerUndo(
            withTarget: self,
            selector: #selector(applyImageWidth(_:)),
            object: NSNumber(value: Double(current))
        )
    }
}

/// 为 `public.png` 附件提供可缩放视图；图片内容由附件的 fileType 决定。
@MainActor
final class ImageAttachmentViewProvider: NSTextAttachmentViewProvider {
    override func loadView() {
        tracksTextAttachmentViewBounds = true
        guard let attachment = textAttachment else { return }
        view = ResizableImageView(attachment: attachment)
    }
}
