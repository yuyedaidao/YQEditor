# 修复仓库审计报告中的 16 项问题

## Context

`NotesRichTextEditor`（iOS 26+，UITextView + TextKit 2）已完成首版，14 个测试全绿，但对全仓通读后确认了 4 个必修 bug、9 项应修缺陷/债务、3 项优化点：

- 图片缩放手柄的显隐判据把图片像素高度当字符数（#1）；
- 零长选区在段落交界处命中两段（#2）；
- 勾选清单的删除线装饰复用 `.strikethroughStyle`，取消勾选会抹掉用户手动删除线（#3）；
- `imageToInsert` 延迟清空导致同图插入两次（#4）；
- 撤销不恢复选区、换文档不清撤销栈、换主题不生效、RTFD 样式 `zip` 静默错位、每次键入全文档深比较、全局注册 `public.png` 的附件视图 provider、关键 bug 无测试、死代码（#5–#13）；
- 勾选装饰 O(n) 全扫、零长选区强调不高亮、`insertImage` 缺宽度下限（#14–#16）。

目标：全部修掉，零新增第三方依赖，保持现有公开 API 契约（除明确删除的死代码），并为每个真 bug 留一条可复现的回归测试。

## Approach

按“先正确性、后性能、最后清理”分批改，每批自带测试；所有改动集中在本包内，不动 Demo 结构（仅在需要人工验收时运行 Demo）。

三个已确认的方向决定：
- #10 采用**操作级增量 undo**（用户已选）：撤销记录只保存受影响段落的「前/后」两份局部内容，与文档总大小脱钩；不做命令级全量快照。
- #11 采用 **TextKit 2 的 `NSTextLayoutManagerDelegate` 按类型返回 provider**（用户已选），不换自定义 UTI，避免动 RTFD 包内文件类型。
- #3 采用**装饰不落盘、载入后重新推导**（用户已选）：装饰只是派生显示态。

## Files to modify

- `Packages/NotesRichTextEditor/Sources/NotesRichTextEditor/Layout/Attachments.swift`（#1 #11 #13）
- `Packages/NotesRichTextEditor/Sources/NotesRichTextEditor/Model/ParagraphEditing.swift`（#2）
- `Packages/NotesRichTextEditor/Sources/NotesRichTextEditor/Core/TextEditingSession.swift`（#3 #14 #16）
- `Packages/NotesRichTextEditor/Sources/NotesRichTextEditor/Views/RichEditorTextView.swift`（#5 #6 #7 #9 #11 #15）
- `Packages/NotesRichTextEditor/Sources/NotesRichTextEditor/Public/RichEditorView.swift`（#4 #7 #9）
- `Packages/NotesRichTextEditor/Sources/NotesRichTextEditor/Model/ParagraphStyle.swift`（#3 #8 #13）
- `Packages/NotesRichTextEditor/Sources/NotesRichTextEditor/Public/EditorCommand.swift`（#13）
- `Packages/NotesRichTextEditor/Tests/NotesRichTextEditorTests/*.swift`（#12，新增 `EditorViewTests.swift`）

## Reuse

- `ParagraphEditing.paragraphRange(in:at:)` —— #2 零长选区直接复用它，不再新写边界判断。
- `ParagraphEditing.paragraphRanges(in:)` + `style(in:at:)` —— #3/#14 段落遍历与样式读取沿用。
- `RichTextAttribute`（`Model/ParagraphStyle.swift`）—— #3 的自定义属性键加在这里，沿用现有命名空间。
- `NSTextAttachmentViewProvider` / `ImageAttachmentViewProvider` —— #11 只换注册方式，类本身不动。
- `TextEditingSession.setDocument` + `normalize()` —— #7 换主题后复用它重刷样式，与 `handleContentSizeCategoryChange()` 同一套路径。
- `TextEditingSession.performChange(_:)` —— 已经是 setTextStyle / setList / toggleEmphasis / indent / toggleChecklist 五个命令的唯一漏斗，#10 只改这一个地方即可覆盖它们（`insertNewline` / `insertImage` 另有两处）。
- `ParagraphEditing.paragraphRanges(in:intersecting:)` —— #10 用它算「受影响段落并集」作为撤销记录的作用范围，与命令自身改写的范围天然一致。
- `RichEditorTextView.handleTap` 现有的 session→sync→registerUndo→notifyChange 流程保持不变，只把 `registerUndo(snapshot:)` 换成新的记录构造。

## Steps

### A. 必修（正确性）

- [x] **#1 图片手柄显隐**（`Attachments.swift:127`）：删掉 `paragraphLength` hack，改为在 `enclosingTextView?.textStorage` 中枚举 `.attachment` 找到 `=== attachment` 的真实 `NSRange`；`isActive = NSIntersectionRange(selected, attachmentRange).length > 0`（拖选命中图片字符，或光标落在图片字符内 → 显示）。加 `shortcut:` 注释说明枚举是 O(n) 且图片数很少。验收标准 R7.4。
- [x] **#2 零长选区段落**（`ParagraphEditing.swift:40`）：`range.length == 0` 时返回 `[paragraphRange(in: text, at: range.location)]`，删除闭区间 filter。
- [x] **#3 勾选装饰不再吃掉手写删除线**（`TextEditingSession.swift:322` + `ParagraphStyle.swift`）：
  - 新增内部键 `RichTextAttribute.checklistStrike`，标记“这条删除线是勾选装饰加的”；
  - `applyChecklistDecoration()`：勾选时，仅对**原本没有** `.strikethroughStyle` 的 run 加删除线并打标记（原本有手写删除线的 run 只改颜色、不打标记）；取消勾选或段落退出清单时，只删除带标记的 `.strikethroughStyle` 并清标记，不动手写删除线；
  - `RichTextDocument.data(from:)` 序列化前在副本上剥离装饰（删掉带标记的删除线/标记 + 勾选期的次要文字色），`attributedString(from:)` 载入后由 `normalize()` 重新推导——保证“装饰只是派生显示态、从不落盘”，避免 RTFD 往返后取消勾选删不掉装饰线。
- [x] **#4 同图插入两次**（`RichEditorView.swift:47`）：`uiView.insertImage(image)` 后同步 `imageToInsert.wrappedValue = nil`，删除 `DispatchQueue.main.async` 延迟清空。
- [x] **#12 回归测试**（与对应批次同批提交）：`NSRange(location: 3, length: 0)` 的段落边界；勾选→取消后手写删除线仍在；RTFD 装饰不落盘 + 往返后取消勾选能清掉装饰线；图片手柄显隐判据抽成纯函数后直测（`imageRange` + `selected` → Bool，不依赖视图层级）。

### B. 应修（状态与序列化）

- [x] **#5 撤销恢复选区**：并入 #10 —— 撤销记录里带 `beforeSelection` / `afterSelection`（见下），`restore` 应用记录后把 `selectedRange` 设回当时的值（clamp 到文档长度）。
- [x] **#6 换文档清撤销栈**：`RichEditorTextView.setDocument(_:)` 末尾 `undoManager?.removeAllActions()`。撤销改造后 `restore` 不再走 `setDocument`（改走 `session.replace`），所以清栈不会打断撤销链；`handleContentSizeCategoryChange` 用的是 `session.setDocument`，不受影响。
- [x] **#10 操作级增量撤销**（`TextEditingSession` + `RichEditorTextView`）：
  - 会话侧新增内部 `struct TextEdit { let before: NSRange; let beforeText: NSAttributedString; let after: NSRange }` 与 `private(set) var lastEdit: TextEdit?`；
  - `performChange` 改成 `performChange(in scope: NSRange, _ body:)`：入参命令作用范围 → 用 `ParagraphEditing.paragraphRanges(in:intersecting:)` 取首段起点到末段终点的并集作为 `scope`（命中为空时退回 `safeRange(range)`）→ 记录 `beforeText = text.attributedSubstring(from: scope)` 与 `lengthBefore`（**只拷贝受影响的几段**）→ 执行 body → `delta = text.length - lengthBefore` → `lastEdit = TextEdit(before: scope, beforeText: beforeText, after: NSRange(location: scope.location, length: scope.length + delta))`；
  - 不变式：命令的所有改动必须落在 `[scope.location, scope.location + scope.length + delta)` 内。现有命令都满足（属性写入限于命中段落；`ensureChecklistMarker` / `removeChecklistMarker` 只动段首标记；`insertNewline` / `insertImage` 以插入点所在段落为 scope，插入内容与随后的 `apply` 都在该段内）；
  - 删除会话里的 `undoManager` 属性、`init(undoManager:)` 参数、`registerUndo(snapshot:)`、`restore(_:)` 和 `insertNewline`/`insertImage` 里的 `text.copy()` 全量快照；新增 `public func replace(_ range: NSRange, with: NSAttributedString)`（`safeRange` + `replaceCharacters`，不 normalize——内容来自此前的快照，已是规范化结果）；
  - 视图侧新增 `private struct Snapshot { let range: NSRange; let text: NSAttributedString; let selection: NSRange }` 与 `private final class UndoRecord: NSObject { let target: Snapshot; let inverse: Snapshot }`（`@objc` selector 参数必须是 NSObject 子类）；`recordUndo(beforeSelection:)` 在命令后用 `session.lastEdit` + `textStorage.attributedSubstring(from: lastEdit.after)` 组装记录并 `registerUndo`；
  - `@objc restore(_ record:)`：`session.replace(record.target.range, with: record.target.text)` → `syncFromSession()` → `selectedRange = clamp(record.target.selection)` → 注册 target/inverse 互换的反向记录 → `notifyChange()` + `refreshToolbarState()`；
  - `perform` / `insertImage` / `shouldChangeTextIn`（回车拦截）/ `handleTap` 四处都改成「先记 `beforeSelection`，执行命令，`recordUndo(beforeSelection:)`」；
  - 新增内部注入点 `var undoManagerOverride: UndoManager?` 与 `activeUndoManager` 计算属性：无窗口的 `UITextView` 不创建撤销管理器，单测需要它（`ResizableImageView.applyImageWidth` 走 `enclosingTextView?.undoManager` 也改用同一入口）。
  - 内存效果：每条撤销记录从 O(文档) 降为 O(受影响段落)；注意 `syncFromSession()` 仍是整段 `textStorage.setAttributedString`（既有行为，本次不动），所以单次命令仍是 O(文档) 时间、只是不再额外持有整份拷贝。
- [x] **#7 主题生效**：`RichEditorView.updateUIView` 增加 `uiView.theme = theme`；`RichEditorTextView.applyTheme()` 同时 `session.theme = theme` 并按 `handleContentSizeCategoryChange()` 的方式重刷既有文本，让已输入内容跟随新配色。
- [x] **#8 RTFD 样式长度校验**（`ParagraphStyle.swift:109`）：`styles` 非空且 `styles.count != paragraphs.count` 时 `throw CocoaError(.fileReadCorruptFile)`；保留“缺少坐标样式表 → 用默认样式”的既有兼容路径。
- [x] **#11 去掉进程级 provider 注册**：删除 `registerAttachmentViewProvider()` 里的 `NSTextAttachment.registerViewProviderClass(_:forFileType: "public.png")`，改为让 `RichEditorTextView` 实现 `NSTextLayoutManagerDelegate` 的 `textLayoutManager(_:viewProviderFor:parentView:location:)`，只在附件是 `ImageAttachment` 时返回 `ImageAttachmentViewProvider`，并给 `textLayoutManager?.delegate` 赋值。若该回调在本机 TextKit 2 上不触发（需实机验证），回退方案：给 `ImageAttachment` 用自定义 fileType `com.yq.notes.image` 并只注册该类型，同时确认 RTFD 往返仍能还原图片。

### C. 体验与性能

- [x] **#15 零长选区强调高亮**：`refreshToolbarState()` 中，`selection.length == 0` 时用 `NSRange(location: max(selection.location - 1, 0), length: 1)` 探测（与 iOS 备忘录“光标处属性”一致），不改 `ParagraphEditing.hasEmphasis` 的语义。
- [x] **#16 图片宽度下限**：`insertImage` 中 `let width = max(min(maxWidth * theme.defaultImageWidthRatio, downsampled.size.width), 1)`，避免 view 未布局时负宽度。
- [x] **#14 勾选装饰只处理受影响段落**：把 `applyChecklistDecoration()` 拆出 `applyChecklistDecoration(in paragraph: NSRange)`，`toggleChecklist` 只刷该段；`normalize()` 仍走全量版本（载入/重排时需要）。若拆分后全量/局部两条路径出现重复代码，保留一个参数化实现即可。
- [x] **#9 键入不再全文档深比较**（`RichEditorView.updateUIView`）：先用 `uiView.textStorage.length != attributedText.length` 短路，长度相等才做 `!=` 深比较（长度不同的键入路径完全省掉 O(n)）；保留 `context.coordinator.isEditing` 抑制。

### D. 清理

- [x] **#13 删死代码**：`ImageDownsampler.downsampledData(from:maxPixelDimension:)`、`RichTextAttribute.attachmentKind`、`AttachmentKind`、`EditorStrings.formatting` / `attachmentImage`。删前对每项 `grep -rn` 确认无引用（当前已确认零调用）。

## Verification

1. 单元测试（每批都跑）：
   `cd Packages/NotesRichTextEditor && xcodebuild -scheme NotesRichTextEditor -destination 'platform=iOS Simulator,name=iPhone 17' test`
   期望：原 14 个测试仍绿（`testUndoRestoresPreviousFormatting` 需改写到视图级，见下）+ 新增回归测试绿。
2. 逐条对照验收：新增测试要能在**打补丁前**失败、打补丁后通过（对 #1/#2/#3/#8 各验证一次 diff 反向运行）。
3. 视图级测试（`@MainActor` 直接构造 `RichEditorTextView` + `undoManagerOverride`）：换主题后正文颜色/背景变化（#7）、`setDocument` 后 `undoManager` 无可用动作（#6）、撤销/重做后 `selectedRange` 回到记录值（#5/#10）、连续三次命令的撤销记录互不干扰（#10）、撤销图片插入后文档长度回到插入前（#10）。原 `testUndoRestoresPreviousFormatting` 迁到 `EditorViewTests.swift`，不再依赖 `TextEditingSession(undoManager:)`。
4. 人工冒烟（Demo，模拟器）：多图文档里点选单张图片 → 只有该图四角手柄出现；光标在段首调“标题” → 只改当前段；清单项手写删除线 + 勾选/取消 → 删除线仍在；插入同一张图一次只出现一张；切换 Demo 主题 → 立即生效；Cmd-Z 连续撤销格式命令与回车，光标回到当时位置。
5. 回归确认（#11）：Demo 中图片附件仍可拖角缩放；`git grep "registerViewProviderClass"` 无残留。

## 风险与取舍（交付时一并说明）

- #3 采用“装饰不落盘 + 标记属性”方案：内部 `textStorage` 会多一个非公开属性键；`RichTextDocument.data(from:)` 输出与内存态不再逐字节一致（但往返行为不变）。
- #11 依赖 `NSTextLayoutManagerDelegate` 在 iOS 26 上的实际触发时机，需实机/模拟器验证；不成立则走自定义 UTI 回退。
- #10 撤销改为增量记录后，`TextEditingSession` 不再持有 `undoManager`（公开初始化器签名变化，属于内部 SDK 可接受的破坏性升级）；记录了“改动全在作用范围内”的不变式——将来若新增跨段落的批量命令，必须自己按并集传 scope，否则撤销会漏内容（在 `performChange` 上加注释说明）。
- `syncFromSession()` 仍是整段 `textStorage.setAttributedString`（本次不动），所以单次命令的时间复杂度仍与文档长度相关；本次只解决“每次命令额外持有一整份文档拷贝”的内存问题。
