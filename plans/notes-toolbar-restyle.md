# 复刻 iPhone 备忘录工具条样式 + 文字颜色

## Context

参考图（`~/Downloads/IMG_8125.jpg` 工具条、`IMG_8126.jpg` 格式卡片、`IMG_8128.PNG` 文字颜色菜单）就是 iPhone 备忘录 iOS 26 的真实截图。而 iOS 26 备忘录这两块 UI **本身就是系统组件**：

- 键盘上方的浮动胶囊工具条 = `UIToolbar` 作为 `inputAccessoryView`，iOS 26 自动给玻璃胶囊与 7pt 内缩外观。
- 「格式」卡片 = `UITextFormattingViewController`（iOS 18+，本机 SDK 27.2 已确认存在），标题栏 / 样式条 / B I U S + 颜色 / 列表 / 缩进都是它自带的分组。
- 文字颜色 = 该面板 `textColor` 组件调起系统 `UIColorPickerViewController`（参考图 3 的 6 色菜单是备忘录的私有实现，系统面板走的是系统取色器）。

当前 SDK 的工具条是自己拼的 `UIInputView` + `UIScrollView` + 自绘按钮 + `UIMenu`，格式面板根本不存在。**本次改为系统优先**：删掉自绘工具条与菜单，接 `UIToolbar` 与 `UITextFormattingViewController`，再补上系统面板能提供、而当前模型缺的「文字颜色」。

## 已确认的系统 API（本机 SDK 头文件与 Swift 接口核对过）

`iPhoneSimulator27.2.sdk/System/Library/Frameworks/UIKit.framework/Headers/`

```swift
@available(iOS 18.0, *)
UITextFormattingViewController.Configuration(groups: [ComponentGroup])
configuration.formattingStyles: [FormattingStyle]?          // (styleKey, title: LocalizedStringResource, attributes)
UITextFormattingViewController.Component.component(.fontAttributes, .regular)   // 组件键: formattingStyles
ComponentGroup.group([Component])                                              //   fontAttributes / textColor
vc.delegate: UITextFormattingViewController.Delegate?                          //   listStyles / textIndentation
vc.formattingDescriptor: FormattingDescriptor?                                 //   highlight / fontPicker / fontSize …
vc.formattingDescriptor = FormattingDescriptor(attributes: [Key: Any])          // 推当前状态进面板

protocol Delegate {
  func textFormattingViewController(_ vc:, didChangeValue: ChangeValue)
  optional func textFormattingDidFinish(_ vc:)
}
enum ChangeValue { case bold(Bool), italic(Bool), underline(Bool), strikethrough(Bool),
  textColor(UIColor), textList(TextList?), increaseIndentation, decreaseIndentation,
  highlight(Highlight?), formattingStyle(String), font(UIFont), fontSize(Double), … }
```

`ChangeValue` 在 ObjC 侧 `init` 不可用（`NS_UNAVAILABLE`），单元测试无法构造它 —— 纯映射逻辑要单独抽出才可测。

## 参考图里系统不直接给的部分

| 参考元素 | 系统是否覆盖 | 处理 |
|---|---|---|
| 工具条 5 个图标位 | 图标由我们选（SF Symbols） | `UIBarButtonItem(image:)` + 弹性间隔 |
| 「格式」文字项 | 无系统项 | `UIBarButtonItem(title: "格式")` |
| 核对清单 | 系统面板只有 圆点/连字符/数字 列表 | 保留工具条按钮 → 现有 `EditorCommand.setList(.checklist)` |
| 样式条（标题/小标题/副标题/正文/等宽） | `formattingStyles` + `FormattingStyle` 自定义 key | 用现有 5 个 `TextStyle` 喂进去 |
| 高亮（笔） | `highlight` 组件 | 映射到现有 `.toggleEmphasis(.highlight)` |
| 文字颜色 5 色 | `textColor` 组件 → 系统取色器 | 新增 `.setTextColor(UIColor?)` |

## 与旧实现的差异（评审请重点看这几条）

1. 工具条从 7 格变 5 格：格式｜核对清单｜插入图片｜撤销｜重做。编号/圆点/连字符列表、双向缩进、B I U S、高亮、样式全部在系统格式面板里，工具条不再重复摆一遍（参考图 1 里前 5 项也正是这个构成）。
2. 格式卡片由系统 sheet 承载（贴底、圆角、无 grabber、自定义 detent），**左右 7pt 留白没有**——那是备忘录粘贴浮动卡片的私有外观，系统 sheet 不做窄边距。其余（标题+关闭、样式条、分组、金色选中态）都是系统样式，与参考图一致。
3. 文字颜色走系统取色器，不是参考图 3 的 6 色固定菜单。要 1:1 复刻那 6 色就得自己实现菜单 + 调色板存储，与「优先系统组件」相冲突，本次不做。

## Decisions

1. 范围：工具条 + 格式面板，不动导航栏、不动正文字号/边距。
2. 工具条用 `UIToolbar`，条目用系统 `UIBarButtonItem`，靠 `flexibleSpace` 均分，交给 iOS 26 玻璃外观，**不自绘任何背景/圆角/阴影**。
3. 格式面板用 `UITextFormattingViewController` + 自定义 `Configuration(groups:)` 与 `formattingStyles`，委托映射回现有 `EditorCommand`。
4. 点「格式」收起键盘 → present 面板；面板关闭（`textFormattingDidFinish` 或关闭按钮）→ 收起并 `becomeFirstResponder()` 恢复光标。
5. 文字颜色是本次唯一新增的文档能力；不引入调色板枚举，直接存 `UIColor`。

## Approach

1. **`FormatToolbar` 重写为 `UIToolbar`**：`final class FormatToolbar: UIToolbar`，init 里装 5 个 item（`格式` title item、`checklist`/`photo`/`arrow.uturn.backward`/`arrow.uturn.forward` image item），中间塞 `flexibleSpace`。保留 `onCommand`、`onShowFormatPanel`、`update(state:)` 三个入口，现有调用点不改签名。自绘的分隔线、胶囊、选中底色、`UIMenu` 全部删除。
2. **`TextFormattingPanel`（新文件，≈100 行）**：一个 `@MainActor` 小类型，负责
   - 组装 `Configuration(groups: [styles 组, fontAttributes 组, textColor 组, listStyles+textIndentation 组, highlight 组])`，`formattingStyles` 由 `TextStyle.allCases` 生成（`styleKey = rawValue`，`title` 用 `EditorStrings.name(for:)`，`attributes` 用 `theme.font(for:)` 生成预览）；
   - 持有 `UITextFormattingViewController` 并实现 `Delegate`；
   - `present(from:descriptor:)` / `descriptor` 同步；
   - 把 `ChangeValue` 翻译成 `EditorCommand`：**映射本身拆成纯函数**（`command(forStyleKey:)`、`command(forList:)`、`command(forHighlight:)`、`emphasisCommand(_:enabled:)`），委托里只做 `switch` 调用，方便单测。
3. **展示方式**：`sheetPresentationController` + `Detent.custom { _ in 300 }`、`prefersGrabberVisible = false`、`largestUndimmedDetentIdentifier` 指向该 detent（背后正文不压黑）、`prefersEdgeAttachedInCompactHeight = true`。呈现前 `resignFirstResponder()` 收键盘，符合参考图 2 无键盘的样子。
4. **文字颜色落到模型**：
   - `EditorCommand.setTextColor(UIColor?)`，`nil` 表示回默认色。
   - `TextEditingSession.setTextColor(_:in:)` 只改 `.foregroundColor`，走已有 `performChange` 记录撤销。
   - 现有三处「一律刷回 `theme.textColor`」的逻辑必须改成「只在当前色等于主题色时才刷」：`RichEditorTextView.reapplyThemeAttributes()`、`updateTypingAttributes()`、`TextEditingSession.applyChecklistDecoration()` 的未勾选分支。判据是**旧主题色**（`applyTheme` 时先取旧 `theme` 再比较），不新增标记属性，RTFD 往返天然保色。
5. **`RichTextView` 接线**：`inputAccessoryView = toolbar` 不变；`toolbar.onShowFormatPanel = { self?.presentFormatPanel() }`；`refreshToolbarState()` 继续驱动 `update(state:)`；`applyTheme` 后若面板可见则重推 descriptor。

`EditorCommand` 只新增一个 case，已有 case 语义不变；`EditorState` 不动（面板状态用 `FormattingDescriptor(attributes:)` 从光标处真实属性构造）。

## Files to modify

- `Packages/NotesRichTextEditor/Sources/NotesRichTextEditor/Views/FormatToolbar.swift` — 重写为 `UIToolbar`（自绘子视图、分隔线、`UIMenu` 删除）
- `Packages/NotesRichTextEditor/Sources/NotesRichTextEditor/Views/TextFormattingPanel.swift` — **新增**：系统格式面板的配置、委托与纯映射函数
- `Packages/NotesRichTextEditor/Sources/NotesRichTextEditor/Views/RichEditorTextView.swift` — 面板呈现/同步、颜色安全的主题重刷与 typing attributes
- `Packages/NotesRichTextEditor/Sources/NotesRichTextEditor/Core/TextEditingSession.swift` — `setTextColor`、勾选装饰保色
- `Packages/NotesRichTextEditor/Sources/NotesRichTextEditor/Public/EditorCommand.swift` — `.setTextColor(UIColor?)`
- `Packages/NotesRichTextEditor/Tests/NotesRichTextEditorTests/TextFormattingPanelTests.swift` — **新增**：纯映射用例
- `Packages/NotesRichTextEditor/Tests/NotesRichTextEditorTests/TextEditingSessionTests.swift` — 追加颜色用例
- `Packages/NotesRichTextEditor/Tests/NotesRichTextEditorTests/EditorViewTests.swift` — 换主题保色
- `README.md` — 工具条/面板描述、能力清单（颜色、系统组件）

`Model/EditorTheme.swift` 预计不改：工具条与面板都用系统外观，不需要新的主题色。

## Reuse

- 命令通道不变：工具条/面板都只产 `EditorCommand`，经 `RichEditorTextView.perform(_:)` 下发，撤销、通知、状态刷新沿用现有链路。
- 样式、列表、强调、缩进的实现全部复用 `TextEditingSession` 已有方法（`setTextStyle` / `setList` / `toggleEmphasis` / `setIndentLevel`），`setList` 的「同类型再点即取消」、numbered 复用同一 `NSTextList` 的行为不改。
- 文案继续放 `EditorStrings`；字体继续用 `EditorTheme.font(for:contentSizeCategory:)`。
- 面板状态用系统 `FormattingDescriptor(attributes:)` 直接从光标属性构造，不扩展 `EditorState`。

## Steps

- [x] `FormatToolbar` 改成 `UIToolbar` 子类：5 个 item + `flexibleSpace`，`update(state:)` 控制选中/启用，删掉自绘视图与 `UIMenu`
- [x] `TextFormattingPanel`：`Configuration(groups:)`、`formattingStyles`（5 个 TextStyle）、`descriptor` 同步、`Delegate` 实现、纯映射函数
- [x] `RichEditorTextView`：`presentFormatPanel()`（收键盘 → present sheet → 推 descriptor）、`textFormattingDidFinish` 收面板并恢复第一响应者、正文被点回时收面板
- [x] `EditorCommand.setTextColor` + `TextEditingSession.setTextColor`
- [x] 颜色安全三处改造：`reapplyThemeAttributes`、`updateTypingAttributes`、`applyChecklistDecoration` 未勾选分支（比较旧主题色后再刷）
- [x] 测试：
  - `TextFormattingPanelTests`：styleKey→`setTextStyle`、`TextList?`→`setList`（含 nil→`.none`）、highlight→toggle、`bold(true/false)`→toggle、未覆盖的 ChangeValue 返回 nil
  - `TextEditingSessionTests`：设色/清除、RTFD 往返保色、勾选再取消保色
  - `EditorViewTests`：换主题后自定义色仍在、默认色随主题变
- [x] README 同步（系统组件来源、颜色能力、已知差异：sheet 无 7pt 边距、系统取色器）

## 实现记录（执行后回填）

系统组件按原计划落地，实际代码与计划的差异如下，评审请对照这几条：

1. `UITextFormattingViewController.FormattingDescriptor` 在 Swift 侧是**结构体**（`public struct`），赋值前必须是 `var`；`formattingDescriptor` 也整块赋值。
2. `EditorTheme.font(for:contentSizeCategory:)` 没有默认参数，`TextFormattingPanel.init` 因此多带一个 `contentSizeCategory: UIContentSizeCategory`（宿主取 `traitCollection.preferredContentSizeCategory`）。
3. `EditorCommand` 补了 `Equatable`：测试要断言映射结果，且 `UIColor` 本身可比较。
4. 清单染色比计划更严：勾选和取消勾选**两个分支**都只在当前色属于主题色时才染色，否则不动。只改未勾选分支会让「先设色再勾选再取消」丢掉用户自选色。
5. `updateTypingAttributes()` 改成**沿用光标处的颜色**，而不是比较主题色——否则一按键自定义色就没了。
6. 面板状态推回时额外写 `descriptor.formattingStyleKey`，让样式条能高亮当前段落样式（系统无法从我们的段落模型推断）。
7. 正文被点回（`textViewDidBeginEditing`）时收起面板。

验证结果：`xcodebuild test -scheme NotesRichTextEditor -destination 'platform=iOS Simulator,name=iPhone 17'` → 38 tests, 0 failures；`xcodebuild -scheme YQEditor ... build` → BUILD SUCCEEDED。

## Verification

```bash
cd Packages/NotesRichTextEditor
xcodebuild test -scheme NotesRichTextEditor -destination 'platform=iOS Simulator,name=iPhone 17'
cd ../.. && xcodebuild -scheme YQEditor -destination 'platform=iOS Simulator,name=iPhone 17' build
```

模拟器逐项对照参考图：

1. 工具条：5 项、等间距、玻璃胶囊浮动、距键盘 7pt、横向不溢出；撤销/重做随状态灰化。**若 iOS 26 未自动给浮动胶囊外观**，只加最小修正（`UIToolbarAppearance` 透明底 + 圆角），不回到自绘。
2. 格式面板：点「格式」键盘收起、面板贴底滑入；标题+关闭、样式条（标题选中金色）、B I U S 组、列表组、缩进组齐全；关闭后键盘与光标位置恢复。
3. 文字颜色：面板颜色项调起系统取色器，选色生效；切深色模式、改 Dynamic Type 后自定义色不丢，正文默认色跟随主题。
4. 撤销/重做覆盖样式、强调、列表、缩进、颜色、工具条按钮操作。
5. 中文输入法组合输入期间点工具条不打断候选。

## UI 验收

- `device`：iPhone 18 Pro Max（`010AA2D5-64A8-4957-B4BF-F47E2CAA7672`），iOS 27.2，已 booted
- `app`：`com.yq.editor.demo`，起始屏是单页编辑器
- `steps`：
  1. `xcrun simctl launch booted com.yq.editor.demo`
  2. 点击正文区域让键盘弹出，输入 `验收测试`
  3. 点击键盘上方工具条里的 `格式`
  4. 等面板滑入后点样式条里的 `标题`
  5. 点面板右上角关闭按钮，等键盘回来
  6. 再点 `格式`，点颜色项调起系统取色器，随便选一个颜色后关闭取色器与面板
  7. 点工具条里的 `核对清单`
- `postconditions`：
  - 步骤 3 之后：无障碍快照里能 grep 到 `格式`（面板标题）、`标题`（样式条）、`项目符号`、`缩进`；键盘不可见
  - 步骤 5 之后：无障碍快照里能 grep 到键盘按键（如 `space`），且正文首行字号明显大于其余行
  - 步骤 7 之后：无障碍快照里能 grep 到 `核对清单` 按钮处于选中态，且段落前出现勾选圆点

## 验收记录（第二轮，模拟器实跑）

第一轮验收报 INCOMPLETE（视觉验收未执行，P2 键盘恢复未证）。本轮实跑后处理如下：

已修：

1. **P0 崩溃**：点「格式」App 直接 abort（`-[UIFont _fontScaledLikeTextStyle:…]` → TextFormattingUI）。原因是 `FormattingStyle.attributes` 里放了 `UIFontMetrics.scaledFont(for:)` 的产物，系统面板会对预览字体再缩放一次。改 `EditorTheme` 拆出 `unscaledFont(for:)`，面板预览用它；补 `EditorThemeTests` 复现该路径。
2. **P2 键盘不回来**：`resumeEditingAfterPanel()` 改为在 `dismiss(animated:completion:)` 的 completion 里 `becomeFirstResponder()`（`TextFormattingPanel.dismiss` 增 completion 参数）。实测关闭面板后键盘状态 soft。
3. **面板初始无选中态**：`pushPanelState(force:)`，present 前强制推一次，样式条/粗体/颜色才有当前值。
4. **选中态是 App 默认蓝**：面板 `view.tintColor = theme.tintColor`，改回备忘录的金色。
5. **样式条顺序**：`TextStyle` 声明顺序改为 title, heading, subheading, body, monospaced，与参考图「标题/小标题/副标题」一致。

已实测通过（iPhone 18 Pro Max / iOS 27.2）：

- 工具条 5 项等间距、玻璃外观、撤销/重做按可用性灰化、核对清单选中态。
- 点「格式」→ 键盘收起 → sheet 贴底滑入；关闭 → 键盘与光标回来。
- 样式条切「标题」生效；颜色项调起系统取色器，选色写入正文；撤销可回退颜色；高亮笔生效；核对清单给全文加勾选圆点。
- 深色模式：正文/工具条/面板配色正确，自定义色保留。

仍与参考图不同（系统组件边界，已写 README）：

- 工具条是每个按钮一个玻璃圆球，参考图是一整条胶囊。`sharesBackground` 在弹性间隔下不合并，`fixedSpace` 会把按钮挤进溢出菜单，故保留系统默认外观。
- 面板 sheet 无 7pt 侧边距；文字颜色走系统取色器而非 6 色固定菜单。

## 第三轮：工具条条目与自定义（用户反馈后修正）

第一轮复刻时把工具条砍到 5 项（其余都塞进格式面板），这是偏离原始需求的改动：要求是「工具条摆已经实现的功能」。本轮改回并补上自定义能力。

- `Public/ToolbarItem.swift`（新）：`public enum ToolbarItem`，13 个 case —— format / checklist / lists / indentDecrease / indentIncrease / bold / italic / underline / strikethrough / highlight / insertImage / undo / redo。
- `FormatToolbar` 重写：由 `[ToolbarItem]` 生成按钮，一格 74pt，胶囊宽度 = 工具条宽度 − 14（靠 customView 的 `intrinsicContentSize` 上报），条目超宽时行内 `UIScrollView` 横滑 —— 与参考图「右侧露出半个格子」一致。列表项用 `UIButton.menu` 挂四项菜单；强调项按 `EditorState.emphases` 上金色。
- `RichEditorTextView.toolbarItems`（`public var`，默认 `.allCases`，didSet 重建按钮）与 `RichEditorView(toolbarItems:)` 参数，宿主可只挑一部分并决定顺序。
- `EditorStrings.label(for:)` 给每个条目统一文案（复用面板那套中文）。
- `ToolbarItemTests`：条目数 13 + 每个都有无障碍名字。

实测（iPhone 18 Pro Max / iOS 27.2）：整条胶囊占满宽度、13 项横滑可达、右侧第 6 格被裁切与参考图一致、深色模式白字暗玻璃、撤销/重做灰化、格式面板照常打开。`xcodebuild test` 41 tests / 0 failures。

## 第四轮：胶囊高度与键盘间距（`plans/notes-toolbar-spacing.md`）

用户反馈「工具条离键盘一点间距都没有」。参考图重测：胶囊 ≈50pt、胶囊底到键盘 ≈4.7pt。

- `FormatToolbar`：`capsuleHeight = 50`（= customView 高，玻璃贴着它画，实测玻璃再内缩 1pt/边 → 视觉 48pt）、`verticalPadding = 2`、`barHeight = 54`；补 `intrinsicContentSize` / `sizeThatFits` 报总高。
- 实测偏差修正：多出来的高度**全落在胶囊下方**（上方只留 ~1.7pt），加上键盘顶部自己让出的 ~2pt，所以不能按对称 6pt 算；`verticalPadding = 6`（总高 62）量出来是 12.3pt 间距，`= 3`（56）是 7.7pt，`= 2`（54）是 5.7pt ✓ 与参考图一致。
- 结果：胶囊 48pt（参考 50）、间距 5.7pt（参考 4.7）、左右仍 7pt；胶囊上沿与编辑区相接，无硬边。
- 回归：13 项横滑、格式面板开合（关闭后键盘 `soft` 回来）、撤销/重做灰化均正常；兜底方案 `ToolbarHost` 未使用（胶囊本来就贴 customView）。

顺手修的选中态：`update(state:)` 里原本还设了 `button.isSelected`，iOS 26 会给工具条上的选中按钮铺一块**实心金色方块**（深色模式下尤其明显），与参考图「只把图标变金」不符 → 删掉 `isSelected`，只保留 `tintColor`。实测浅/深色均为金色字形、无底色块。
