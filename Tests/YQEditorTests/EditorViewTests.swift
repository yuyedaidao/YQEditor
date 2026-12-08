import XCTest
@testable import YQEditor

/// 视图级回归：撤销、换文档、换主题、附件视图都只有经过 `RichEditorTextView` 才暴露。
@MainActor
final class EditorViewTests: XCTestCase {
    private func makeView(_ string: String) -> (RichEditorTextView, UndoManager) {
        let undoManager = UndoManager()
        // 每个命令单独成组才能逐条撤销；真实使用中命令分散在不同事件里。
        undoManager.groupsByEvent = false
        let view = RichEditorTextView()
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        view.undoManagerOverride = undoManager
        view.setDocument(NSAttributedString(string: string))
        return (view, undoManager)
    }

    private func style(_ view: RichEditorTextView, at index: Int) -> ParagraphStyle {
        ParagraphEditing.style(in: view.textStorage, at: index)
    }

    /// `groupsByEvent = false` 时必须显式分组，记录才一一对应命令。
    private func grouped(_ undoManager: UndoManager, _ body: () -> Void) {
        undoManager.beginUndoGrouping()
        body()
        undoManager.endUndoGrouping()
    }

    func testUndoRestoresFormattingAndCaret() {
        let (view, undoManager) = makeView("文字")
        view.selectedRange = NSRange(location: 1, length: 0)
        grouped(undoManager) { view.perform(.setTextStyle(.heading)) }
        XCTAssertEqual(style(view, at: 0).textStyle, .heading)

        view.selectedRange = NSRange(location: 2, length: 0)
        undoManager.undo()
        XCTAssertEqual(style(view, at: 0).textStyle, .body)
        XCTAssertEqual(view.selectedRange, NSRange(location: 1, length: 0), "撤销要把光标带回命令执行时的位置")

        undoManager.redo()
        XCTAssertEqual(style(view, at: 0).textStyle, .heading)
    }

    func testSetDocumentClearsUndoStack() {
        let (view, undoManager) = makeView("第一段")
        grouped(undoManager) { view.perform(.setTextStyle(.heading)) }
        XCTAssertTrue(undoManager.canUndo)

        view.setDocument(NSAttributedString(string: "另一篇"))
        XCTAssertFalse(undoManager.canUndo, "换文档后不能撤销回上一篇内容")
        XCTAssertEqual(view.document.string, "另一篇")
    }

    func testEditorScrollsWithBottomRoomAboveKeyboard() {
        let (view, _) = makeView(String(repeating: "长文内容\n", count: 80))
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 439)
        view.layoutIfNeeded()

        XCTAssertGreaterThan(view.contentSize.height, view.bounds.height, "长文内容必须可滚动")
        XCTAssertGreaterThan(view.contentInset.bottom, 0, "文末需要额外下留白，避免被键盘工具条压住")
    }

    func testConsecutiveCommandsUndoOneAtATime() {
        let (view, undoManager) = makeView("第一段\n第二段")
        view.selectedRange = NSRange(location: 0, length: 0)
        grouped(undoManager) { view.perform(.setTextStyle(.heading)) }
        view.selectedRange = NSRange(location: 4, length: 0)
        grouped(undoManager) { view.perform(.setTextStyle(.title)) }

        undoManager.undo()
        XCTAssertEqual(style(view, at: 4).textStyle, .body)
        XCTAssertEqual(style(view, at: 0).textStyle, .heading, "只应撤销最后一次命令")

        undoManager.undo()
        XCTAssertEqual(style(view, at: 0).textStyle, .body)

        undoManager.redo()
        XCTAssertEqual(style(view, at: 0).textStyle, .heading)
    }

    func testUndoImageInsertRestoresPreviousContent() {
        let (view, undoManager) = makeView("前文")
        view.selectedRange = NSRange(location: 2, length: 0)
        let before = view.textStorage.length

        grouped(undoManager) { view.insertImage(makeTestImage(width: 200, height: 100)) }
        XCTAssertGreaterThan(view.textStorage.length, before)

        undoManager.undo()
        XCTAssertEqual(view.textStorage.length, before)
        XCTAssertEqual(view.document.string, "前文")
    }

    func testThemeChangeAppliesToExistingText() {
        let (view, _) = makeView("文字")
        view.theme = EditorTheme(backgroundColor: .black, textColor: .systemRed, tintColor: .systemBlue)

        XCTAssertEqual(view.backgroundColor, .black)
        XCTAssertEqual(
            view.textStorage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor,
            UIColor.systemRed,
            "换主题后已输入的文字也要跟着变色"
        )
    }

    func testThemeChangeKeepsCustomTextColor() {
        let (view, undoManager) = makeView("彩色文字")
        view.selectedRange = NSRange(location: 0, length: 2)
        grouped(undoManager) { view.perform(.setTextColor(.systemPurple)) }

        view.theme = EditorTheme(backgroundColor: .black, textColor: .systemRed, tintColor: .systemBlue)

        func color(at index: Int) -> UIColor? {
            view.textStorage.attribute(.foregroundColor, at: index, effectiveRange: nil) as? UIColor
        }
        XCTAssertTrue(color(at: 0)?.isEqual(UIColor.systemPurple) == true, "用户自选的文字色不该被换肤抹掉")
        XCTAssertTrue(color(at: 3)?.isEqual(UIColor.systemRed) == true, "默认色仍要跟着新主题变")
    }

    func testImageAttachmentUsesViewProviderInsteadOfDirectRasterDrawing() throws {
        let content = ImageAttachmentContent(
            originalData: makeTestImageData(width: 20, height: 10),
            pixelSize: CGSize(width: 20, height: 10),
            contentType: "public.jpeg"
        )
        let attachment = ImageAttachment(
            content: content,
            thumbnailMaxPixelDimension: 1024
        )
        let host = UITextView()
        host.text = "x"
        let location = try XCTUnwrap(host.textLayoutManager?.documentRange.location)
        let provider = try XCTUnwrap(
            attachment.viewProvider(
                for: host,
                location: location,
                textContainer: host.textContainer
            )
        )

        XCTAssertTrue(provider.tracksTextAttachmentViewBounds)
        XCTAssertTrue(provider.view is ImageAttachmentView)
        XCTAssertNil(provider.view?.layer.contents, "缩略图就绪前不应同步解码原图")
    }

    func testImagePrimaryActionDoesNotChangeSelectionOrDocument() throws {
        let (view, undoManager) = makeView("文字")
        view.selectedRange = NSRange(location: 0, length: 0)
        grouped(undoManager) { view.insertImage(makeTestImage(width: 200, height: 100)) }
        let range = try XCTUnwrap(
            view.textStorage.string.range(of: "\u{FFFC}").map { NSRange($0, in: view.textStorage.string) }
        )
        let attachment = try XCTUnwrap(
            view.textStorage.attribute(.attachment, at: range.location, effectiveRange: nil) as? ImageAttachment
        )
        var tapped: ImageAttachmentContent?
        view.onImageTap = { tapped = $0 }

        let selectionBefore = view.selectedRange
        let documentBefore = view.document
        XCTAssertTrue(view.handleImageTap(attachment))

        XCTAssertEqual(tapped?.id, attachment.content.id)
        XCTAssertEqual(view.selectedRange, selectionBefore)
        XCTAssertEqual(view.document, documentBefore)
    }

    func testConsecutiveInsertedImagesMountWithoutUserScrolling() async throws {
        let (view, undoManager, window) = makeHostedView("前文")
        defer { window.isHidden = true }

        for _ in 0..<2 {
            grouped(undoManager) {
                view.insertImage(originalData: makeTestImageData(width: 4000, height: 3000))
            }
            let attachment = try XCTUnwrap(imageAttachments(in: view).last)
            try await waitUntil(description: "插入后的图片 provider 必须自动进入 viewport") {
                self.imageViews(in: view).contains {
                    $0.textAttachment === attachment && $0.bounds.width > 1
                }
            }
            let imageView = try XCTUnwrap(
                imageViews(in: view).first { $0.textAttachment === attachment }
            )
            try await waitUntil(description: "插入后的图片缩略图必须自动到达图层") {
                attachment.content.latestBitmap != nil && imageView.layer.contents != nil
            }
        }

        let attachments = imageAttachments(in: view)
        XCTAssertEqual(attachments.count, 2)
        XCTAssertTrue(attachments.allSatisfy { $0.content.originalDecodeCount == 0 })

        view.frame = CGRect(x: 0, y: 0, width: 240, height: 480)
        view.layoutIfNeeded()
        let contentIDs = Set(attachments.map(\.content.id))
        try await waitUntil(description: "改变宽度后，两张新增图片都必须使用新的显示宽度") {
            let views = self.imageViews(in: view).filter {
                guard let attachment = $0.textAttachment else { return false }
                return contentIDs.contains(attachment.content.id)
            }
            return views.count == 2 && views.allSatisfy {
                abs($0.bounds.width - view.imageAvailableWidth) < 1
            }
        }
    }

    func testOffscreenInsertedImageScrollsIntoSelfAndMounts() async throws {
        let (view, undoManager, window) = makeHostedView(
            String(repeating: "长文内容\n", count: 60)
        )
        defer { window.isHidden = true }

        view.setContentOffset(
            CGPoint(x: 0, y: max(view.contentSize.height - view.bounds.height, 0)),
            animated: false
        )
        view.selectedRange = NSRange(location: 0, length: 0)
        grouped(undoManager) {
            view.insertImage(originalData: makeTestImageData(width: 4000, height: 3000))
        }

        let attachment = try XCTUnwrap(imageAttachment(in: view))
        try await waitUntil(description: "视口外的新图应自动滚入编辑区") {
            view.contentOffset.y < 100
        }
        try await waitUntil(description: "自动滚入后的新图必须完成挂载") {
            self.imageViews(in: view).contains {
                $0.textAttachment === attachment && $0.bounds.width > 1
            }
        }
    }

    func testEditingAfterLargeImagesRestoresImageViewsWithoutScrolling() async throws {
        let (view, undoManager, window) = makeHostedView("前文\n后文")
        defer { window.isHidden = true }

        grouped(undoManager) {
            view.insertImage(originalData: makeTestImageData(width: 4000, height: 3000))
            view.insertImage(originalData: makeTestImageData(width: 4000, height: 3000))
        }
        let attachments = imageAttachments(in: view)
        XCTAssertEqual(attachments.count, 2)

        try await waitUntil(description: "两张图片都应在编辑后仍位于当前视口") {
            attachments.allSatisfy {
                self.imageView(for: $0, in: view)?.superview != nil
                    && $0.content.latestBitmap != nil
            }
        }
        let imageViews = try attachments.map { attachment in
            try XCTUnwrap(self.imageView(for: attachment, in: view))
        }
        let images = try imageViews.map { try XCTUnwrap($0.layer.contents) as AnyObject }
        let offsetBeforeEdit = view.contentOffset

        // 同时模拟 TextKit 可能制造的三种损坏：provider view 被摘除、
        // 被临时隐藏，以及 CALayer.contents 被清空。
        imageViews[0].removeFromSuperview()
        imageViews[1].isHidden = true
        imageViews[1].layer.contents = nil

        let caret = view.textStorage.length
        view.textStorage.replaceCharacters(in: NSRange(location: caret, length: 0), with: "编辑")
        view.selectedRange = NSRange(location: caret + 2, length: 0)
        view.textViewDidChange(view)
        view.textViewDidChangeSelection(view)

        try await waitUntil(description: "普通编辑后图片视图必须自动恢复，不能等滚动") {
            attachments.allSatisfy {
                guard let imageView = self.imageView(for: $0, in: view) else { return false }
                return imageView.superview != nil
                    && !imageView.isHidden
                    && imageView.alpha > 0
                    && imageView.layer.contents != nil
            }
        }
        for (attachment, expectedImage) in zip(attachments, images) {
            let imageView = try XCTUnwrap(self.imageView(for: attachment, in: view))
            XCTAssertTrue(
                (imageView.layer.contents as AnyObject?) === expectedImage,
                "恢复显示只能复用已有位图，不能重新生成缩略图"
            )
        }
        XCTAssertEqual(view.contentOffset, offsetBeforeEdit, "普通编辑修复图片时不能改变滚动位置")
        XCTAssertEqual(
            attachments.map { attachment in
                self.imageViews(in: view).filter { $0.textAttachment === attachment }.count
            },
            [1, 1],
            "恢复逻辑必须幂等，不能叠出重复图片视图"
        )
    }

    func testIMECompositionAfterLargeImagesKeepsImagesMounted() async throws {
        let (view, undoManager, window) = makeHostedView("前文\n后文")
        defer { window.isHidden = true }

        grouped(undoManager) {
            view.insertImage(originalData: makeTestImageData(width: 4000, height: 3000))
            view.insertImage(originalData: makeTestImageData(width: 4000, height: 3000))
        }
        let attachments = imageAttachments(in: view)
        try await waitUntil(description: "输入法测试前图片应先完成显示") {
            attachments.allSatisfy {
                self.imageView(for: $0, in: view)?.layer.contents != nil
            }
        }

        view.becomeFirstResponder()
        view.selectedRange = NSRange(location: view.textStorage.length, length: 0)
        view.setMarkedText(
            "nihao",
            selectedRange: NSRange(location: 5, length: 0)
        )
        view.unmarkText()
        view.textViewDidChange(view)
        view.textViewDidChangeSelection(view)

        try await waitUntil(description: "输入法提交后图片必须持续可见") {
            attachments.allSatisfy {
                guard let imageView = self.imageView(for: $0, in: view) else { return false }
                return imageView.superview != nil
                    && !imageView.isHidden
                    && imageView.layer.contents != nil
            }
        }
    }

    func testImageFillsAvailableWidthAndReflowsWhenViewResizes() throws {
        let (view, undoManager) = makeView("文字")
        grouped(undoManager) { view.insertImage(makeTestImage(width: 200, height: 100)) }
        view.layoutIfNeeded()

        let attachment = try XCTUnwrap(imageAttachment(in: view))
        let initialWidth = view.imageAvailableWidth
        let initialBounds = textKitBounds(for: attachment, in: view, width: initialWidth)
        XCTAssertEqual(initialBounds.width, initialWidth, accuracy: 0.5)
        XCTAssertEqual(initialBounds.height / initialBounds.width, 0.5, accuracy: 0.01)

        view.frame = CGRect(x: 0, y: 0, width: 240, height: 480)
        view.layoutIfNeeded()

        let narrowerWidth = view.imageAvailableWidth
        XCTAssertLessThan(narrowerWidth, initialWidth)
        let narrowerBounds = textKitBounds(for: attachment, in: view, width: narrowerWidth)
        XCTAssertEqual(narrowerBounds.width, narrowerWidth, accuracy: 0.5, "视图变窄后图片应按新宽度即时计算")
        XCTAssertEqual(narrowerBounds.height / narrowerBounds.width, 0.5, accuracy: 0.01, "重排只能改尺寸，不能破坏比例")
    }

    func testRTFDImageIsReflowedToCurrentEditorWidth() throws {
        let session = TextEditingSession()
        session.insertImage(makeTestImage(width: 400, height: 200), at: NSRange(location: 0, length: 0), maxWidth: 320)
        let data = try RichTextDocument.data(from: session.text)
        let restored = try RichTextDocument.attributedString(from: data)

        let (view, _) = makeView("")
        view.setDocument(restored)
        view.layoutIfNeeded()

        let attachment = try XCTUnwrap(imageAttachment(in: view))
        let bounds = textKitBounds(
            for: attachment,
            in: view,
            width: view.imageAvailableWidth
        )
        XCTAssertEqual(bounds.width, view.imageAvailableWidth, accuracy: 0.5, "载入后不沿用旧宽度，按当前编辑区铺满")
        XCTAssertEqual(bounds.height / bounds.width, 0.5, accuracy: 0.01)
    }

    func testDeletingImageRemovesOverlayButKeepsEditorAttached() throws {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        let (view, undoManager) = makeView("前文")
        container.addSubview(view)
        grouped(undoManager) {
            view.insertImage(makeTestImage(width: 400, height: 200))
        }
        view.layoutIfNeeded()

        let attachment = try XCTUnwrap(imageAttachment(in: view))
        let (provider, overlay) = try installOverlay(for: attachment, in: view)
        XCTAssertTrue(overlay.isDescendant(of: view))

        let range = try XCTUnwrap(
            view.textStorage.string.range(of: "\u{FFFC}").map {
                NSRange($0, in: view.textStorage.string)
            }
        )
        view.textStorage.replaceCharacters(in: range, with: "")
        view.textViewDidChange(view)

        XCTAssertNil(overlay.superview, "删除附件后旧图片层必须移除")
        XCTAssertTrue(view.superview === container, "清理图片层不能误删编辑器视图")
        XCTAssertTrue(provider.view === overlay)
    }

    func testReplacingDocumentRemovesOldImageOverlays() throws {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        let (view, undoManager) = makeView("前文")
        container.addSubview(view)
        grouped(undoManager) {
            view.insertImage(makeTestImage(width: 400, height: 200))
        }
        view.layoutIfNeeded()

        let attachment = try XCTUnwrap(imageAttachment(in: view))
        let (provider, overlay) = try installOverlay(for: attachment, in: view)
        XCTAssertTrue(overlay.isDescendant(of: view))

        view.setDocument(NSAttributedString(string: "另一篇"))

        XCTAssertNil(overlay.superview, "整篇替换后不能残留上一篇的图片层")
        XCTAssertTrue(view.superview === container)
        XCTAssertTrue(provider.view === overlay)
    }

    func testImageProviderLeavesPlacementAndBoundsToTextKit() throws {
        let (view, undoManager) = makeView("前文")
        grouped(undoManager) {
            view.insertImage(makeTestImage(width: 400, height: 300))
            view.insertImage(makeTestImage(width: 400, height: 300))
        }
        view.layoutIfNeeded()

        let attachments = imageAttachments(in: view)
        XCTAssertEqual(attachments.count, 2)
        for attachment in attachments {
            let (provider, overlay) = try installOverlay(for: attachment, in: view, mount: false)
            XCTAssertTrue(provider.tracksTextAttachmentViewBounds)
            XCTAssertNil(
                overlay.superview,
                "图片视图必须由 TextKit 挂到 layout fragment，不能手工叠到文本容器上"
            )
            let bounds = textKitBounds(
                for: attachment,
                in: view,
                width: view.imageAvailableWidth
            )
            XCTAssertEqual(bounds.width, view.imageAvailableWidth, accuracy: 0.5)
            XCTAssertEqual(bounds.height / bounds.width, 0.75, accuracy: 0.01)
        }

        view.frame = CGRect(x: 0, y: 0, width: 260, height: 480)
        view.layoutIfNeeded()
        for attachment in attachments {
            let bounds = textKitBounds(
                for: attachment,
                in: view,
                width: view.imageAvailableWidth
            )
            XCTAssertEqual(bounds.width, view.imageAvailableWidth, accuracy: 0.5)
            XCTAssertEqual(bounds.height / bounds.width, 0.75, accuracy: 0.01)
        }
    }

    func testScrollingTwoLargeImagesReusesBitmapWithoutDecodingOriginals() async throws {
        let (view, undoManager) = makeView(String(repeating: "正文内容\n", count: 60))
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        grouped(undoManager) {
            view.insertImage(originalData: makeTestImageData(width: 4000, height: 3000))
            view.insertImage(originalData: makeTestImageData(width: 4000, height: 3000))
        }
        view.layoutIfNeeded()

        let attachments = imageAttachments(in: view)
        XCTAssertEqual(attachments.count, 2)
        let installations = try attachments.map { try installOverlay(for: $0, in: view) }
        let overlays = installations.map(\.1)

        try await waitUntil {
            attachments.allSatisfy { $0.content.latestBitmap != nil }
        }
        let buildCounts = attachments.map(\.content.thumbnailBuildCount)
        let contents = try overlays.map { try XCTUnwrap($0.layer.contents) as AnyObject }

        let maxOffset = max(view.contentSize.height - view.bounds.height, 0)
        XCTAssertGreaterThan(maxOffset, 0)
        for step in 0..<40 {
            view.setContentOffset(
                CGPoint(x: 0, y: step.isMultiple(of: 2) ? 0 : maxOffset),
                animated: false
            )
            view.layoutIfNeeded()
        }
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(
            attachments.map(\.content.thumbnailBuildCount),
            buildCounts,
            "纯滚动不能重新生成缩略图"
        )
        XCTAssertTrue(
            attachments.allSatisfy { $0.content.originalDecodeCount == 0 },
            "纯滚动不能解码原图"
        )
        for (overlay, image) in zip(overlays, contents) {
            XCTAssertTrue(
                (overlay.layer.contents as AnyObject?) === image,
                "滚动时图片层应继续复用同一个已解码位图"
            )
        }
        XCTAssertTrue(installations.allSatisfy { $0.0.view === $0.1 })
    }

    func testScrollingAfterEditingKeepsImageViewsAndBitmapsStable() async throws {
        let (view, undoManager, window) = makeHostedView("前文\n后文")
        defer { window.isHidden = true }

        grouped(undoManager) {
            view.insertImage(originalData: makeTestImageData(width: 4000, height: 3000))
            view.insertImage(originalData: makeTestImageData(width: 4000, height: 3000))
        }
        let attachments = imageAttachments(in: view)
        try await waitUntil(description: "滚动前图片必须完成显示") {
            attachments.allSatisfy {
                self.imageView(for: $0, in: view)?.layer.contents != nil
            }
        }

        view.selectedRange = NSRange(location: view.textStorage.length, length: 0)
        view.insertText("编辑")
        view.textViewDidChange(view)
        try await waitUntil(description: "编辑后的图片必须立即恢复") {
            attachments.allSatisfy {
                self.imageView(for: $0, in: view)?.layer.contents != nil
            }
        }

        let stableViews = try attachments.map { attachment in
            try XCTUnwrap(self.imageView(for: attachment, in: view))
        }
        let stableContents = try stableViews.map { try XCTUnwrap($0.layer.contents) as AnyObject }
        let buildCounts = attachments.map(\.content.thumbnailBuildCount)
        let maxOffset = max(view.contentSize.height - view.bounds.height, 0)
        XCTAssertGreaterThan(maxOffset, 0)

        for step in 0..<40 {
            view.setContentOffset(
                CGPoint(x: 0, y: step.isMultiple(of: 2) ? 0 : maxOffset),
                animated: false
            )
            view.layoutIfNeeded()
        }
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(attachments.map(\.content.thumbnailBuildCount), buildCounts)
        XCTAssertTrue(attachments.allSatisfy { $0.content.originalDecodeCount == 0 })
        for index in attachments.indices {
            let attachment = attachments[index]
            let expectedView = stableViews[index]
            let expectedContents = stableContents[index]
            let current = try XCTUnwrap(self.imageView(for: attachment, in: view))
            XCTAssertTrue(current === expectedView, "滚动时应继续复用同一图片视图")
            XCTAssertTrue(
                (current.layer.contents as AnyObject?) === expectedContents,
                "滚动时应继续复用同一张缩略图"
            )
        }
    }

    func testScrollingIntoSecondImageBatchMountsVisibleImage() async throws {
        let (view, undoManager, window) = makeHostedView("前文\n后文")
        defer { window.isHidden = true }

        for _ in 0..<2 {
            grouped(undoManager) {
                view.insertImage(originalData: makeTestImageData(width: 4000, height: 3000))
                view.insertImage(originalData: makeTestImageData(width: 4000, height: 3000))
            }
        }
        let attachments = imageAttachments(in: view)
        XCTAssertEqual(attachments.count, 4)
        try await waitUntil(description: "第二批图片的缩略图也应完成生成") {
            attachments.allSatisfy { $0.content.latestBitmap != nil }
        }

        let lastAttachment = try XCTUnwrap(attachments.last)
        if let existing = imageViews(in: view).first(where: { $0.textAttachment === lastAttachment }) {
            existing.removeFromSuperview()
        }

        let maxOffset = max(view.contentSize.height - view.bounds.height, 0)
        view.setContentOffset(CGPoint(x: 0, y: maxOffset), animated: false)
        view.layoutIfNeeded()
        view.scrollViewDidEndDecelerating(view)

        try await waitUntil(description: "滚动结束时，新进入视口的图片必须自动挂载") {
            guard let imageView = self.imageView(for: lastAttachment, in: view) else { return false }
            return imageView.layer.contents != nil && !imageView.isHidden
        }
    }

    private func imageAttachment(in view: RichEditorTextView) -> ImageAttachment? {
        var result: ImageAttachment?
        view.textStorage.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: view.textStorage.length),
            options: []
        ) { value, _, stop in
            guard let attachment = value as? ImageAttachment else { return }
            result = attachment
            stop.pointee = true
        }
        return result
    }

    private func imageAttachments(in view: RichEditorTextView) -> [ImageAttachment] {
        var result: [ImageAttachment] = []
        view.textStorage.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: view.textStorage.length),
            options: []
        ) { value, _, _ in
            guard let attachment = value as? ImageAttachment else { return }
            result.append(attachment)
        }
        return result
    }

    private func makeHostedView(
        _ string: String
    ) -> (RichEditorTextView, UndoManager, UIWindow) {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        let controller = UIViewController()
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.frame = window.bounds

        let (view, undoManager) = makeView(string)
        controller.view.addSubview(view)
        view.frame = controller.view.bounds
        view.layoutIfNeeded()
        return (view, undoManager, window)
    }

    private func imageViews(in root: UIView) -> [ImageAttachmentView] {
        var result: [ImageAttachmentView] = []
        for subview in root.subviews {
            if let imageView = subview as? ImageAttachmentView {
                result.append(imageView)
            }
            result.append(contentsOf: imageViews(in: subview))
        }
        return result
    }

    private func imageView(
        for attachment: ImageAttachment,
        in view: RichEditorTextView
    ) -> ImageAttachmentView? {
        imageViews(in: view).first { $0.textAttachment === attachment && $0.superview != nil }
    }

    private func installOverlay(
        for attachment: ImageAttachment,
        in view: RichEditorTextView,
        mount: Bool = true
    ) throws -> (NSTextAttachmentViewProvider, ImageAttachmentView) {
        let location = try textLocation(of: attachment, in: view)
        let provider = try XCTUnwrap(
            attachment.viewProvider(
                for: view,
                location: location,
                textContainer: view.textContainer
            )
        )
        let overlay = try XCTUnwrap(provider.view as? ImageAttachmentView)
        if mount, overlay.superview == nil {
            overlay.frame = attachment.displayBounds(fittingWidth: view.imageAvailableWidth)
            view.addSubview(overlay)
        }
        return (provider, overlay)
    }

    private func textLocation(
        of attachment: ImageAttachment,
        in view: RichEditorTextView
    ) throws -> any NSTextLocation {
        var attachmentIndex: Int?
        view.textStorage.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: view.textStorage.length),
            options: []
        ) { value, range, stop in
            guard (value as? ImageAttachment) === attachment else { return }
            attachmentIndex = range.location
            stop.pointee = true
        }
        let index = try XCTUnwrap(attachmentIndex)
        let layoutManager = try XCTUnwrap(view.textLayoutManager)
        return try XCTUnwrap(
            layoutManager.location(layoutManager.documentRange.location, offsetBy: index)
        )
    }

    private func textKitBounds(
        for attachment: ImageAttachment,
        in view: RichEditorTextView,
        width: CGFloat
    ) -> CGRect {
        guard let location = view.textLayoutManager?.documentRange.location else {
            return attachment.displayBounds(fittingWidth: width)
        }
        return attachment.attachmentBounds(
            for: [:],
            location: location,
            textContainer: view.textContainer,
            proposedLineFragment: CGRect(x: 0, y: 0, width: width, height: 0),
            position: .zero
        )
    }
}
