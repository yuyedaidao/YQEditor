import XCTest
@testable import YQEditor

@MainActor
final class ToolbarItemTests: XCTestCase {
    /// 宿主可以自定义工具条条目，默认全摆；每个条目在中英文内置本地化中都必须有可读的无障碍名字。
    func testEveryToolbarItemHasLocalizedLabel() {
        XCTAssertEqual(YQEditorToolbarItem.allCases.count, 13)
        let chinese = YQEditorLocalization.bundled(languageCode: "zh-Hans")
        let english = YQEditorLocalization.bundled(languageCode: "en")
        for item in YQEditorToolbarItem.allCases {
            XCTAssertFalse(YQEditorLocalization.system.label(for: item).isEmpty, "\(item) 缺默认按钮名字")
            XCTAssertFalse(chinese.label(for: item).isEmpty, "\(item) 缺中文按钮名字")
            XCTAssertFalse(english.label(for: item).isEmpty, "\(item) 缺英文按钮名字")
        }
        XCTAssertEqual(chinese.format, "格式")
        XCTAssertEqual(english.format, "Format")
        XCTAssertEqual(english.checklist, "Checklist")
    }

    func testToolbarDeduplicatesRepeatedItemsPreservingOrder() {
        let toolbar = FormatToolbar(items: [.bold, .italic, .bold, .undo, .italic])
        XCTAssertEqual(toolbar.displayedItems, [.bold, .italic, .undo], "重复工具条条目必须保序去重")
    }

    func testEmptyToolbarItemsHidesInputAccessoryViewAndRestoresWhenNonEmpty() {
        let view = YQTextView()
        XCTAssertNotNil(view.textView.inputAccessoryView)

        view.toolbarItems = []
        XCTAssertNil(view.textView.inputAccessoryView, "toolbarItems 为空时应自动隐藏键盘工具条")

        view.toolbarItems = [.bold, .italic]
        XCTAssertNotNil(view.textView.inputAccessoryView, "恢复非空 toolbarItems 后应重新挂载工具条")
    }

    func testFormatButtonUsesSemibold17ptFont() throws {
        let toolbar = FormatToolbar(items: [.format])
        let root = try XCTUnwrap(toolbar.items?.first?.customView)
        let formatButton = try XCTUnwrap(findButton(titled: toolbar.localization.format, in: root))
        let font = try XCTUnwrap(formatButton.titleLabel?.font)
        XCTAssertEqual(font.pointSize, 17, accuracy: 0.1)
        let traits = font.fontDescriptor.object(forKey: .traits) as? [UIFontDescriptor.TraitKey: Any]
        let weight = (traits?[.weight] as? CGFloat) ?? 0
        XCTAssertGreaterThanOrEqual(weight, UIFont.Weight.semibold.rawValue - 0.01, "「格式」按钮应使用半粗体字重")
    }

    func testListsMenuHidesNoneSectionWhenInactiveOrChecklist() throws {
        let toolbar = FormatToolbar(items: [.lists], localization: .bundled(languageCode: "zh-Hans"))
        for inactiveKind in [YQParagraphStyle.ListKind.none, .checklist] {
            let sections = toolbar.makeListsMenuElements(for: inactiveKind)
            XCTAssertEqual(sections.count, 1, "未激活标记列表（\(inactiveKind)）时不应显示顶部「无」分组")

            let listMenu = try XCTUnwrap(sections.first as? UIMenu)
            XCTAssertTrue(listMenu.options.contains(.displayInline))
            let actions = listMenu.children.compactMap { $0 as? UIAction }
            XCTAssertEqual(actions.map(\.title), ["项目符号", "短划线", "编号"])
            for action in actions {
                XCTAssertNotNil(action.image, "\(action.title) 必须带有左侧 SF Symbol 图标")
                XCTAssertEqual(action.state, .off, "未激活列表时所有菜单项均不应显示对勾")
            }
        }
    }

    func testListsMenuShowsTopNoneSectionAndCheckmarkForActiveListKind() throws {
        let toolbar = FormatToolbar(items: [.lists], localization: .bundled(languageCode: "zh-Hans"))
        let cases: [(YQParagraphStyle.ListKind, String)] = [
            (.bulleted, "项目符号"),
            (.dashed, "短划线"),
            (.numbered, "编号"),
        ]
        for (activeKind, expectedCheckedTitle) in cases {
            let sections = toolbar.makeListsMenuElements(for: activeKind)
            XCTAssertEqual(sections.count, 2, "激活 \(activeKind) 时应包含顶部「无」与列表项两个内联分组")

            let clearMenu = try XCTUnwrap(sections[0] as? UIMenu)
            XCTAssertTrue(clearMenu.options.contains(.displayInline))
            let clearAction = try XCTUnwrap(clearMenu.children.first as? UIAction)
            XCTAssertEqual(clearAction.title, "无")
            XCTAssertNil(clearAction.image, "顶部「无」选项不应带图标")
            XCTAssertEqual(clearAction.state, .off)

            let listMenu = try XCTUnwrap(sections[1] as? UIMenu)
            let actions = listMenu.children.compactMap { $0 as? UIAction }
            XCTAssertEqual(actions.map(\.title), ["项目符号", "短划线", "编号"])
            for action in actions {
                XCTAssertNotNil(action.image)
                XCTAssertEqual(
                    action.state,
                    action.title == expectedCheckedTitle ? .on : .off,
                    "激活 \(activeKind) 时仅「\(expectedCheckedTitle)」应显示对勾"
                )
            }
        }
    }

    func testListsMenuLocalizationUsesConciseNotesTitles() {
        let chinese = YQEditorLocalization.bundled(languageCode: "zh-Hans")
        XCTAssertEqual([chinese.noList, chinese.bulleted, chinese.dashed, chinese.numbered], ["无", "项目符号", "短划线", "编号"])

        let english = YQEditorLocalization.bundled(languageCode: "en")
        XCTAssertEqual([english.noList, english.bulleted, english.dashed, english.numbered], ["None", "Bulleted", "Dashed", "Numbered"])
    }

    func testListsMenuTappingAlreadyActiveListItemIsNoOpWhileTappingNoneClears() throws {
        let toolbar = FormatToolbar(items: [.lists], localization: .bundled(languageCode: "zh-Hans"))
        var received: [YQEditorCommand] = []
        toolbar.onCommand = { received.append($0) }

        var state = YQEditorState()
        state.listKind = .bulleted
        toolbar.update(state: state)

        let sections = toolbar.makeListsMenuElements(for: .bulleted)
        let clearMenu = try XCTUnwrap(sections[0] as? UIMenu)
        let clearAction = try XCTUnwrap(clearMenu.children.first as? UIAction)
        let listMenu = try XCTUnwrap(sections[1] as? UIMenu)
        let actions = listMenu.children.compactMap { $0 as? UIAction }
        let bulletedAction = try XCTUnwrap(actions.first { $0.title == "项目符号" })
        let numberedAction = try XCTUnwrap(actions.first { $0.title == "编号" })

        // 点击已勾选的「项目符号」应保持不变，不重复派发取消命令。
        bulletedAction.performWithSender(nil, target: nil)
        XCTAssertTrue(received.isEmpty, "再次点击已勾选列表项不应触发取消")

        // 点击其他列表项（编号）正常切换。
        numberedAction.performWithSender(nil, target: nil)
        XCTAssertEqual(received, [.setList(.numbered)])

        // 点击顶部「无」正常清除列表。
        clearAction.performWithSender(nil, target: nil)
        XCTAssertEqual(received, [.setList(.numbered), .setList(.none)])
    }

    func testListsMenuTriggersLiveSyncOnlyWhenListKindChangesAndKeepsStableIdentifiers() throws {
        let toolbar = FormatToolbar(items: [.lists], localization: .bundled(languageCode: "zh-Hans"))
        var syncedKinds: [YQParagraphStyle.ListKind] = []
        toolbar.onListsMenuDidSync = { syncedKinds.append($0) }

        var state = YQEditorState()
        state.listKind = .bulleted
        toolbar.update(state: state)
        // 同状态再次更新（例如同一列表段内继续输入字符）不应重复触发菜单刷新。
        toolbar.update(state: state)
        state.listKind = .none
        toolbar.update(state: state)
        state.listKind = .numbered
        toolbar.update(state: state)

        XCTAssertEqual(syncedKinds, [.bulleted, .none, .numbered], "仅在 listKind 实际变化时才应触发可见菜单同步")

        let deferredRoot = toolbar.makeListsMenu()
        let activeResolved = toolbar.makeResolvedListsMenu(for: .bulleted)
        let inactiveResolved = toolbar.makeResolvedListsMenu(for: .none)
        XCTAssertEqual(deferredRoot.identifier, activeResolved.identifier, "动态菜单与已求值替换菜单必须共享根标识符")
        XCTAssertEqual(activeResolved.identifier, inactiveResolved.identifier)
        XCTAssertEqual(activeResolved.children.count, 2)
        XCTAssertEqual(inactiveResolved.children.count, 1)
    }

    func testHighlightMenuHidesNoneWhenInactiveAndShowsFiveColorsWithSwatches() throws {
        let toolbar = FormatToolbar(items: [.highlight], localization: .bundled(languageCode: "zh-Hans"))
        let sections = toolbar.makeHighlightMenuElements(for: nil)
        XCTAssertEqual(sections.count, 1, "未启用荧光笔时不应显示顶部「无」分组")

        let colorsMenu = try XCTUnwrap(sections.first as? UIMenu)
        XCTAssertTrue(colorsMenu.options.contains(.displayInline))
        let actions = colorsMenu.children.compactMap { $0 as? UIAction }
        XCTAssertEqual(actions.map(\.title), ["紫色", "粉色", "橙色", "薄荷色", "蓝色"])
        for action in actions {
            XCTAssertNotNil(action.image, "\(action.title) 必须带有对应颜色圆点图标")
            XCTAssertEqual(action.state, .off)
        }

        let english = YQEditorLocalization.bundled(languageCode: "en")
        XCTAssertEqual(
            YQHighlightColor.allCases.map(english.name(for:)),
            ["Purple", "Pink", "Orange", "Mint", "Blue"]
        )
    }

    func testHighlightMenuShowsTopNoneCheckmarkIdempotencyAndLiveSync() throws {
        let toolbar = FormatToolbar(items: [.highlight], localization: .bundled(languageCode: "zh-Hans"))
        var received: [YQEditorCommand] = []
        var synced: [YQHighlightColor?] = []
        toolbar.onCommand = { received.append($0) }
        toolbar.onHighlightMenuDidSync = { synced.append($0) }

        var state = YQEditorState()
        state.highlightColor = .purple
        toolbar.update(state: state)
        toolbar.update(state: state)
        XCTAssertEqual(synced, [.purple], "同荧光笔颜色重复刷新不应重复触发可见菜单同步")

        let sections = toolbar.makeHighlightMenuElements(for: .purple)
        XCTAssertEqual(sections.count, 2, "已启用荧光笔时应在顶部显示独立「无」分组")
        let clearAction = try XCTUnwrap((sections[0] as? UIMenu)?.children.first as? UIAction)
        XCTAssertEqual(clearAction.title, "无")
        XCTAssertNil(clearAction.image)

        let actions = try XCTUnwrap((sections[1] as? UIMenu)?.children.compactMap { $0 as? UIAction })
        let purpleAction = try XCTUnwrap(actions.first { $0.title == "紫色" })
        let mintAction = try XCTUnwrap(actions.first { $0.title == "薄荷色" })
        XCTAssertEqual(purpleAction.state, .on)
        XCTAssertEqual(mintAction.state, .off)

        // 点击已勾选的紫色保持不变；点薄荷色切换；点「无」清除。
        purpleAction.performWithSender(nil, target: nil)
        XCTAssertTrue(received.isEmpty)
        mintAction.performWithSender(nil, target: nil)
        clearAction.performWithSender(nil, target: nil)
        XCTAssertEqual(received, [.setHighlight(.mint), .setHighlight(nil)])

        let deferredRoot = toolbar.makeHighlightMenu()
        let resolved = toolbar.makeResolvedHighlightMenu(for: .purple)
        XCTAssertEqual(deferredRoot.identifier, resolved.identifier)
    }

    private func findButton(titled title: String, in root: UIView) -> UIButton? {
        if let button = root as? UIButton, button.title(for: .normal) == title {
            return button
        }
        for subview in root.subviews {
            if let found = findButton(titled: title, in: subview) {
                return found
            }
        }
        return nil
    }
}
