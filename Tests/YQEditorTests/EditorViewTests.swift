import XCTest
@testable import YQEditor

/// 视图级回归：撤销、换文档、换主题、附件视图都只有经过 `YQEditorTextView` 才暴露。
@MainActor
final class EditorViewTests: XCTestCase {
    private func makeView(_ string: String) -> (YQEditorTextView, UndoManager) {
        let undoManager = UndoManager()
        // 每个命令单独成组才能逐条撤销；真实使用中命令分散在不同事件里。
        undoManager.groupsByEvent = false
        let view = YQEditorTextView()
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        view.undoManagerOverride = undoManager
        view.setDocument(NSAttributedString(string: string))
        return (view, undoManager)
    }

    private func style(_ view: YQEditorTextView, at index: Int) -> YQParagraphStyle {
        YQParagraphEditing.style(in: view.textStorage, at: index)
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
        view.theme = YQEditorTheme(backgroundColor: .black, textColor: .systemRed, tintColor: .systemBlue)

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

        view.theme = YQEditorTheme(backgroundColor: .black, textColor: .systemRed, tintColor: .systemBlue)

        func color(at index: Int) -> UIColor? {
            view.textStorage.attribute(.foregroundColor, at: index, effectiveRange: nil) as? UIColor
        }
        XCTAssertTrue(color(at: 0)?.isEqual(UIColor.systemPurple) == true, "用户自选的文字色不该被换肤抹掉")
        XCTAssertTrue(color(at: 3)?.isEqual(UIColor.systemRed) == true, "默认色仍要跟着新主题变")
    }

    func testImageAttachmentUsesViewProviderInsteadOfDirectRasterDrawing() throws {
        let content = YQImageContent(
            source: .data(makeTestImageData(width: 20, height: 10)),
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
        var tapped: YQImageContent?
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
        view.delegateProxy.textViewDidChange(view)
        view.delegateProxy.textViewDidChangeSelection(view)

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
        view.delegateProxy.textViewDidChange(view)
        view.delegateProxy.textViewDidChangeSelection(view)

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
        let session = YQEditorSession()
        session.insertImage(makeTestImage(width: 400, height: 200), at: NSRange(location: 0, length: 0), maxWidth: 320)
        let data = try YQEditorDocument.data(from: session.text)
        let restored = try YQEditorDocument.attributedString(from: data)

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
        view.delegateProxy.textViewDidChange(view)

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
        view.delegateProxy.textViewDidChange(view)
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

        let lastAttachment = try XCTUnwrap(attachments.last)
        if let existing = imageViews(in: view).first(where: { $0.textAttachment === lastAttachment }) {
            existing.removeFromSuperview()
        }

        let maxOffset = max(view.contentSize.height - view.bounds.height, 0)
        view.setContentOffset(CGPoint(x: 0, y: maxOffset), animated: false)
        view.layoutIfNeeded()
        view.delegateProxy.scrollViewDidEndDecelerating(view)

        try await waitUntil(description: "滚动结束时，新进入视口的图片必须自动挂载并懒解码出缩略图") {
            guard let imageView = self.imageView(for: lastAttachment, in: view) else { return false }
            return lastAttachment.content.latestBitmap != nil
                && imageView.layer.contents != nil
                && !imageView.isHidden
        }
    }

    func testSessionSharesTextStorageAsSingleSourceOfTruth() {
        let (view, undoManager) = makeView("第一段\n第二段")
        XCTAssertTrue(view.editingSession.text === view.textStorage, "内核必须直接共享 textStorage，避免双份拷贝")

        view.selectedRange = NSRange(location: 0, length: 3)
        grouped(undoManager) { view.perform(.setTextStyle(.heading)) }
        XCTAssertTrue(view.editingSession.text === view.textStorage)

        grouped(undoManager) { view.insertImage(originalData: makeTestImageData(width: 200, height: 100)) }
        XCTAssertTrue(view.editingSession.text === view.textStorage)

        undoManager.undo()
        XCTAssertTrue(view.editingSession.text === view.textStorage)

        view.setDocument(NSAttributedString(string: "新文档"))
        XCTAssertTrue(view.editingSession.text === view.textStorage, "setDocument 必须原地更新存储，不得替换底层引用")
        XCTAssertEqual(view.editingSession.text.string, "新文档")
    }

    func testMultipleEditorInstancesIsolateImageDisplayRegistries() async throws {
        let (editorA, undoA, windowA) = makeHostedView("文档 A")
        let (editorB, undoB, windowB) = makeHostedView("文档 B")
        defer {
            windowA.isHidden = true
            windowB.isHidden = true
        }

        grouped(undoA) { editorA.insertImage(originalData: makeTestImageData(width: 400, height: 300)) }
        grouped(undoB) { editorB.insertImage(originalData: makeTestImageData(width: 400, height: 300)) }

        let attachmentA = try XCTUnwrap(imageAttachment(in: editorA))
        let attachmentB = try XCTUnwrap(imageAttachment(in: editorB))

        try await waitUntil(description: "两个编辑器的图片都应完成挂载与渲染") {
            self.imageView(for: attachmentA, in: editorA)?.layer.contents != nil
                && self.imageView(for: attachmentB, in: editorB)?.layer.contents != nil
        }

        // 清空编辑器 A 的文档会回收编辑器 A 的图片视图，绝不能误删编辑器 B 的图片视图。
        editorA.setDocument(NSAttributedString(string: "已清空"))

        XCTAssertNil(editorA.imageDisplayRegistry.existingView(for: attachmentA.content.id))
        let survivingB = try XCTUnwrap(self.imageView(for: attachmentB, in: editorB))
        XCTAssertNotNil(survivingB.superview, "清理编辑器 A 不得影响编辑器 B 中正常显示的图片")
        XCTAssertNotNil(survivingB.layer.contents)
    }

    func testInsertingImageDecodesThumbnailOnlyOnceWithoutFallbackScaleDoubleDecode() async throws {
        let (view, undoManager, window) = makeHostedView("前文")
        defer { window.isHidden = true }

        grouped(undoManager) {
            view.insertImage(originalData: makeTestImageData(width: 2400, height: 1800))
        }
        let attachment = try XCTUnwrap(imageAttachment(in: view))

        try await waitUntil(description: "图片挂载后应由视图层完成一次缩略图解码") {
            self.imageView(for: attachment, in: view)?.layer.contents != nil
        }
        try await Task.sleep(nanoseconds: 120_000_000)

        XCTAssertEqual(
            attachment.content.thumbnailBuildCount,
            1,
            "图片插入到挂载全程只应按真实 displayScale 解码一次，不能先 2x 再 3x 重复解码"
        )
        XCTAssertEqual(attachment.content.originalDecodeCount, 0)
    }

    func testOffscreenInsertedImageDoesNotDecodeThumbnailUntilMounted() async throws {
        let longText = String(repeating: "长文段落内容\n", count: 80)
        let (view, _) = makeView(longText)
        let session = view.editingSession
        session.insertImage(
            originalData: makeTestImageData(width: 1200, height: 800),
            at: NSRange(location: session.text.length, length: 0),
            maxWidth: 300
        )

        let attachment = try XCTUnwrap(imageAttachment(in: view))
        try await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertEqual(
            attachment.content.thumbnailBuildCount,
            0,
            "未挂载/未进入视口的图片不应提前消耗 CPU 解码缩略图"
        )
        XCTAssertNil(attachment.thumbnail)
    }

    func testLocalIntersectingParagraphRangesMatchesFullScanOnLongDocument() {
        let lines = (0..<500).map { "第 \($0) 段测试文本内容" }.joined(separator: "\n") + "\n"
        let text = NSAttributedString(string: lines)
        let allParagraphs = YQParagraphEditing.paragraphRanges(in: text)

        let probes: [NSRange] = [
            NSRange(location: 0, length: 0),
            NSRange(location: 0, length: 5),
            NSRange(location: allParagraphs[120].location + 2, length: 30),
            NSRange(location: allParagraphs[499].location, length: allParagraphs[499].length),
            NSRange(location: text.length, length: 0),
            NSRange(location: text.length, length: 5)
        ]

        for probe in probes {
            let expected: [NSRange]
            if probe.length == 0 {
                expected = [YQParagraphEditing.paragraphRange(in: text, at: probe.location)]
            } else {
                let filtered = allParagraphs.filter {
                    NSIntersectionRange($0, probe).length > 0 || ($0.length == 0 && $0.location == probe.location)
                }
                expected = filtered
            }
            let actual = YQParagraphEditing.paragraphRanges(in: text, intersecting: probe)
            XCTAssertEqual(actual, expected, "局部扫描结果必须与全篇切分过滤完全等价（probe=\(probe)）")
        }
    }

    // MARK: - 阶段二：无选区输入格式、清单精确交互与混合撤销

    func testZeroLengthEmphasisAndTextColorUpdateTypingAttributesAndApplyToTypedText() {
        let (view, undoManager) = makeView("普通")
        view.selectedRange = NSRange(location: 2, length: 0)

        view.perform(.toggleEmphasis(.bold))
        view.perform(.setTextColor(.systemBlue))
        XCTAssertFalse(undoManager.canUndo, "无选区预设输入格式不应产生空撤销记录")
        XCTAssertTrue(YQParagraphEditing.emphases(in: view.typingAttributes).contains(.bold))
        XCTAssertTrue((view.typingAttributes[.foregroundColor] as? UIColor)?.isEqual(UIColor.systemBlue) == true)

        view.insertText("加粗")
        XCTAssertTrue(YQParagraphEditing.hasEmphasis(.bold, in: view.textStorage, range: NSRange(location: 2, length: 2)))
        XCTAssertTrue(
            (view.textStorage.attribute(.foregroundColor, at: 2, effectiveRange: nil) as? UIColor)?
                .isEqual(UIColor.systemBlue) == true
        )

        // 光标移动到加粗文字之后，typingAttributes 应自动继承粗体。
        view.selectedRange = NSRange(location: 4, length: 0)
        view.delegateProxy.textViewDidChangeSelection(view)
        XCTAssertTrue(YQParagraphEditing.emphases(in: view.typingAttributes).contains(.bold))
    }

    func testChecklistHitTestingRejectsTrailingBlankSpace() {
        let (view, undoManager, window) = makeHostedView("买菜")
        defer { window.isHidden = true }

        grouped(undoManager) { view.perform(.setList(.checklist)) }
        view.layoutIfNeeded()

        // 点击该行最右侧空白区域，绝不能误判命中圆点。
        let trailingBlankPoint = CGPoint(x: view.bounds.width - 12, y: 24)
        XCTAssertNil(view.checklistMarkerLocation(at: trailingBlankPoint), "点击清单行尾空白处不应误触发勾选")

        // 点击圆点本身位置应准确命中索引 0。
        let markerPoint = CGPoint(x: view.textContainerInset.left + 12, y: view.textContainerInset.top + 12)
        XCTAssertEqual(view.checklistMarkerLocation(at: markerPoint), 0, "点击圆点热区应准确命中清单附件")
    }

    func testBackspaceAtChecklistContentStartExitsChecklistAndSupportsUndo() {
        let (view, undoManager) = makeView("买菜")
        grouped(undoManager) { view.perform(.setList(.checklist)) }
        XCTAssertEqual(view.textStorage.string, "\u{FFFC}\t买菜")

        // 模拟光标在正文首字符（location = 2）按退格键删除制表符（range = {1, 1}）。
        view.selectedRange = NSRange(location: 2, length: 0)
        var allowed = true
        grouped(undoManager) {
            allowed = view.delegateProxy.textView(view, shouldChangeTextIn: NSRange(location: 1, length: 1), replacementText: "")
        }
        XCTAssertFalse(allowed, "清单前缀退格应由编辑器接管")
        XCTAssertEqual(view.textStorage.string, "买菜", "退格退出清单应保留正文文字")
        XCTAssertEqual(style(view, at: 0).listKind, .none)

        undoManager.undo()
        XCTAssertEqual(view.textStorage.string, "\u{FFFC}\t买菜", "撤销退出清单应恢复圆点与制表符")
        XCTAssertEqual(style(view, at: 0).listKind, .checklist)
    }

    func testCaretInsideChecklistPrefixClampsToContentStart() {
        let (view, undoManager) = makeView("买菜")
        grouped(undoManager) { view.perform(.setList(.checklist)) }

        view.selectedRange = NSRange(location: 0, length: 0)
        view.delegateProxy.textViewDidChangeSelection(view)
        XCTAssertEqual(view.selectedRange, NSRange(location: 2, length: 0), "光标落到圆点前应自动矫正到正文起点")
    }

    func testMixedCommandsUndoAndRedoRestoreFullState() {
        let (view, undoManager) = makeView("第一行")
        view.selectedRange = NSRange(location: 0, length: 3)
        grouped(undoManager) { view.perform(.setList(.checklist)) }
        grouped(undoManager) { view.perform(.toggleEmphasis(.bold)) }
        view.selectedRange = NSRange(location: view.textStorage.length, length: 0)
        grouped(undoManager) {
            _ = view.delegateProxy.textView(view, shouldChangeTextIn: view.selectedRange, replacementText: "\n")
        }

        XCTAssertEqual(YQParagraphEditing.paragraphRanges(in: view.textStorage).count, 2)

        // 连续撤销 3 步回到初始纯文本。
        undoManager.undo()
        undoManager.undo()
        undoManager.undo()
        XCTAssertEqual(view.textStorage.string, "第一行")
        XCTAssertEqual(style(view, at: 0).listKind, .none)

        // 连续重做 3 步完整恢复。
        undoManager.redo()
        undoManager.redo()
        undoManager.redo()
        XCTAssertEqual(YQParagraphEditing.paragraphRanges(in: view.textStorage).count, 2)
        XCTAssertEqual(style(view, at: 0).listKind, .checklist)
    }

    // MARK: - 阶段三：DelegateProxy 转发、YQEditorController 与本地化

    func testExternalDelegateReceivesForwardedEventsWithoutBreakingSDK() {
        final class SpyDelegate: NSObject, UITextViewDelegate {
            var didChangeCount = 0
            var didChangeSelectionCount = 0
            var didEndEditingCount = 0
            var willBeginDraggingCount = 0

            func textViewDidChange(_ textView: UITextView) { didChangeCount += 1 }
            func textViewDidChangeSelection(_ textView: UITextView) { didChangeSelectionCount += 1 }
            func textViewDidEndEditing(_ textView: UITextView) { didEndEditingCount += 1 }
            func scrollViewWillBeginDragging(_ scrollView: UIScrollView) { willBeginDraggingCount += 1 }
        }

        let (view, undoManager) = makeView("条目")
        let spy = SpyDelegate()
        view.delegate = spy

        XCTAssertTrue(view.delegate === spy, "对外读取 delegate 应返回宿主设置的代理")
        XCTAssertTrue(
            view.delegateProxy.responds(to: #selector(UIScrollViewDelegate.scrollViewWillBeginDragging(_:))),
            "SDK 未实现的 UIScrollViewDelegate 方法应能通过 responds(to:) 暴露并转发"
        )

        // 验证 SDK 内部列表回车逻辑未被外部 delegate 破坏。
        grouped(undoManager) { view.perform(.setList(.bulleted)) }
        view.selectedRange = NSRange(location: 2, length: 0)
        grouped(undoManager) {
            let allowed = view.delegateProxy.textView(view, shouldChangeTextIn: view.selectedRange, replacementText: "\n")
            XCTAssertFalse(allowed, "列表回车仍应由 SDK 内部处理")
        }
        XCTAssertEqual(style(view, at: view.selectedRange.location).listKind, .bulleted)

        // 验证通知类事件同步转发到宿主外部代理（此前设置 selectedRange 已正常触发过选区转发）。
        let selectionCountBefore = spy.didChangeSelectionCount
        XCTAssertGreaterThan(selectionCountBefore, 0, "UIKit 触发的选区变化应已真实转发到外部代理")
        view.delegateProxy.textViewDidChange(view)
        view.delegateProxy.textViewDidChangeSelection(view)
        view.delegateProxy.textViewDidEndEditing(view)
        XCTAssertEqual(spy.didChangeCount, 1)
        XCTAssertEqual(spy.didChangeSelectionCount, selectionCountBefore + 1)
        XCTAssertEqual(spy.didEndEditingCount, 1)
    }

    func testRichEditorControllerQueuesBeforeAttachAndSyncsState() throws {
        let controller = YQEditorController()
        XCTAssertFalse(controller.isAttached)
        XCTAssertThrowsError(try controller.exportDocumentData())

        // 挂载前入队文档与样式命令。
        controller.setDocument(NSAttributedString(string: "控制器标题"))
        controller.perform(.setTextStyle(.title))

        let (view, undoManager) = makeView("")
        controller.attach(to: view)

        XCTAssertTrue(controller.isAttached)
        XCTAssertEqual(view.textStorage.string, "控制器标题")
        XCTAssertEqual(controller.state.textStyle, .title, "控制器状态应实时反映最新段落样式")

        grouped(undoManager) {
            controller.perform(.setList(.checklist))
        }
        XCTAssertEqual(controller.state.listKind, .checklist)
        XCTAssertTrue(controller.state.canUndo)

        let exported = try controller.exportDocumentData()
        XCTAssertFalse(exported.isEmpty)

        controller.detach(from: view)
        XCTAssertFalse(controller.isAttached)
    }

    func testCustomLocalizationAppliesToEditorAndToolbar() {
        let custom = YQEditorLocalization(format: "Style", editorLabel: "Custom Notes Area")
        let view = YQEditorTextView(theme: .notes, localization: custom)
        XCTAssertEqual(view.accessibilityLabel, "Custom Notes Area")

        let english = YQEditorLocalization.bundled(languageCode: "en")
        view.localization = english
        XCTAssertEqual(view.accessibilityLabel, "Text Editor")
    }

    private func imageAttachment(in view: YQEditorTextView) -> ImageAttachment? {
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

    private func imageAttachments(in view: YQEditorTextView) -> [ImageAttachment] {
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
    ) -> (YQEditorTextView, UndoManager, UIWindow) {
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
        in view: YQEditorTextView
    ) -> ImageAttachmentView? {
        imageViews(in: view).first { $0.textAttachment === attachment && $0.superview != nil }
    }

    private func installOverlay(
        for attachment: ImageAttachment,
        in view: YQEditorTextView,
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
        in view: YQEditorTextView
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
        in view: YQEditorTextView,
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
