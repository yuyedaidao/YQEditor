# Spec — notes-rich-text-editor

开源 iOS 富文本编辑器 SDK `YQEditor`。归档后本文件描述该 capability 应有的**完整行为**。

## 平台与形态

- 目标：iOS 26.0+，仅 iPhone。Swift 6，SwiftUI 壳 + TextKit 2 内核。
- 分发：Swift Package `YQEditor`，库产品与模块名均为 `YQEditor`，可被任意 iOS App 以本地或远端依赖引入；接入代码使用 `import YQEditor`。
- Demo：Xcode target、scheme 与产物为 `YQEditorDemo`；其 Swift 模块名与 SDK 模块 `YQEditor` 不同，避免自导入。
- 不提供旧 SDK 名称的产品别名或转发模块。
- SDK 不做任何 IO：无磁盘、无网络、无数据库、无单例状态。

## R1 文档模型

- R1.1 文档值类型为 `NSAttributedString`。所有格式都以字符属性或段落属性表达，不依赖隐藏标记字符。
- R1.2 支持的字符属性：`font`、`underlineStyle`、`strikethroughStyle`、`backgroundColor`（高亮）、`foregroundColor`。
- R1.3 段落属性由 SDK 公开的 `ParagraphStyle` 表达，正交两轴：`textStyle`（`.title` / `.subheading` / `.heading` / `.body` / `.monospaced`）、`listKind`（`.none` / `.bulleted` / `.dashed` / `.numbered` / `.checklist`）；另有 `indentLevel`（0…5）与 `checklistState`（`.unchecked` / `.checked`）。编号列表的显示序号由 `NSTextList` 自动推导，不存字段。
- R1.4 段落属性写入 `NSAttributedString` 的自定义 key，读取时缺省回落到 `.body` + `.none` + `indentLevel 0`，未知值同样回落而不抛错。
- R1.5 SDK 不规定存储格式；提供 `RichTextDocument` 往返辅助：二进制 plist 容器（`version` / `rtfd` / `paragraphStyles`），同时保住 RTFD 携带的行内属性与图片、以及系统 RTFD 不认识的段落样式。

## R2 视图

- R2.1 `RichEditorView(attributedText:theme:imageToInsert:onInsertImageRequest:)` 在 SwiftUI 中嵌入编辑区，宽度撑满、随键盘收缩。
- R2.2 传入新文档时替换内容并保持光标尽量贴近原偏移。
- R2.3 文本或选择变化时回调最新 `NSAttributedString`（同一次编辑只回调一次）。
- R2.4 编辑区可上下滚动、可选中、可复制粘贴；长文滚动到底时，最后一行不会被键盘或格式工具条遮挡，粘贴富文本保留受支持的属性。

## R3 段落样式

- R3.1 切换样式作用于选择区间覆盖的全部段落；无选择时作用于当前段落。
- R3.2 五种文本样式各有独立字形（字体、字号、字重、行距），随 Dynamic Type 缩放。
- R3.3 样式的默认字形由 `EditorTheme` 提供，调用方可替换而无需改 SDK 内部。
- R3.4 切换样式不改变已有行内强调与缩进。

## R4 列表

- R4.1 列表类型互斥且与文本样式正交：进入列表保留当前文本样式。
- R4.2 回车在列表段落后延续同类列表（下一段），编号列表序号加一。
- R4.3 空列表项上车回车退出列表，恢复为正文段落且不残留标记字符。
- R4.4 取消列表后段落保留文本内容。
- R4.5 列表标记（项目符号 / 短划线 / 编号 / 清单圆点）为排版装饰，不属于文本内容，复制粘贴与导出时不出现。

## R5 核对清单

- R5.1 清单段落行首显示可点击圆点；未勾选为空心圆，勾选为对勾。
- R5.2 点击圆点切换 `checklistState`：勾选时该段落文字加删除线并使用次要文字色；取消时恢复原属性。
- R5.3 勾选状态是段落属性，随文档内容导出、可往返。
- R5.4 点击圆点不改变光标位置、不触发行内强调切换。

## R6 行内强调

- R6.1 粗体、斜体、下划线、删除线、高亮各自可施加、取消、叠加，作用于选区；无选择时不施加并保持状态。
- R6.2 取消强调时只移除该强调属性，其余强调与样式保留。
- R6.3 强调在跨段落选择时对每段逐段生效。

## R7 图片（图文混排）

- R7.1 图片以 `NSTextAttachment` 形式内联在文档中，独占一个段落，位于前后文字之间；图片始终按编辑区可用宽度等比显示。
- R7.2 SDK 提供插入命令：`insertImage(UIImage, at: selection)`；Demo 通过相册选择（PhotosPicker）调用同一命令。
- R7.3 编辑器内只绘制缩略图：目标像素为 min(显示宽度 × 屏幕倍率, 1024)，从压缩数据直接解码；完整原图随 RTFD 打包，插入后内存不随原图尺寸暴涨。
- R7.4 图片不提供缩放手柄；编辑区宽度变化（旋转、分屏、Dynamic Type）时，图片自动重新等比铺满可用宽度。
- R7.5 选中图片后可删除；删除后文字重新排布，不残留空段落塌陷、不留下孤立附件属性。
- R7.6 图片随文档内容导出（RTFD 往返、复制粘贴）后仍可显示；载入时保留原图数据、按当前编辑区宽度重建缩略图并铺满。
- R7.7 图片段落不参与段落样式切换（切样式同时选中图片段落时只作用于文字部分）。
- R7.8 图片与清单圆点同为 attachment，选中、删除、粘贴时互不干扰。点击图片通过宿主回调展示完整原图，不改变光标位置与文档内容。
- R7.9 纯滚动不重新生成缩略图；只有编辑区宽度变化或首次布局才刷新显示图。

## R8 缩进

- R8.1 缩进/减缩进作用于选择覆盖的段落，每层固定宽度；0 为下限，5 为上限，越界为无操作而非错误。
- R8.2 缩进影响列表标记位置与文字换行悬挂。

## R9 撤销与重做

- R9.1 文本编辑与全部格式命令（含图片插入/删除）进入系统 `UndoManager`，`undo` / `redo` 可逐次回退与恢复。
- R9.2 一次格式命令撤销后，属性恢复为命令前状态；不出现半格式状态。
- R9.3 撤销栈不出现在 SDK 之外，SDK 不持有全局状态。

## R10 格式工具条

- R10.1 键盘弹出时在键盘上方显示格式工具条；随键盘高度与安全区自适应。
- R10.2 工具条显示：段落样式入口、五种强调、四类列表、图片插入、缩进/减缩进、撤销/重做。
- R10.3 工具条状态与当前选区实际属性实时一致；混合状态显示为未激活。
- R10.4 点击工具条按钮不收起键盘、不丢失选区。

## R11 输入法正确性

- R11.1 中文 IME marked text 期间 SDK 不改写 marked range 之外的内容，不丢字。
- R11.2 候选确认后，新增文字继承插入点的段落样式与行内强调。
- R11.3 marked text 期间格式命令不可用，不产生格式错位。

## R12 可访问性

- R12.1 编辑区与工具条按钮带本地化无障碍标签（中文），清单段落暴露勾选状态，图片暴露尺寸说明。
- R12.2 支持系统放大字体、粗体文本辅助功能与减弱动态效果，不破版。

## R13 质量门

- R13.1 `xcodebuild build` 与 `xcodebuild test` 在 iOS 26.5 模拟器通过。
- R13.2 单元测试覆盖：段落属性写入/读取与未知值回落、样式切换范围、列表延续与编号、清单勾选往返、缩进边界、撤销重做、RTFD 往返、图片降采样与往返。
- R13.3 README 给出接入示例与已知限制；LICENSE 为 MIT。
- R13.4 SDK 包名、库产品名、模块名、测试 target 与导入名统一为 `YQEditor`；Demo target、scheme 与产物统一为 `YQEditorDemo`；活跃代码与接入文档不保留旧 SDK 名称。

## 场景

每个场景对应 brief 验收表中的一个验收项，是 Runtime 提取验收条目的依据。

#### Scenario: SDK 可被引用并构建
- **Given** Demo App `YQEditorDemo` 以本地包方式依赖 `YQEditor`
- **When** 在 iOS 26.5 模拟器目标执行 `xcodebuild build`
- **Then** 构建成功，产物含 Demo App 与 SDK 模块
- Acceptance: A1

#### Scenario: 内容绑定与回传
- **Given** 一个传入初始富文本的 `RichEditorView`
- **When** 在编辑区键入文字
- **Then** 调用方收到一次回调，内容含最新文字与属性，且与编辑区显示一致
- Acceptance: A2

#### Scenario: 切换段落样式
- **Given** 一段正文
- **When** 光标置于段内并选择「小标题」
- **Then** 该段字形按小标题主题变化，行内强调与缩进保持不变，相邻段落不受影响
- Acceptance: A3

#### Scenario: 列表施加与延续
- **Given** 一段正文
- **When** 施加编号列表并连续回车三次，再在空的列表项上回车
- **Then** 前三段序号依次为 1、2、3，空列表项回车后退出列表且标记消失
- Acceptance: A4

#### Scenario: 清单勾选
- **Given** 一段核对清单
- **When** 点击行首圆点
- **Then** 圆点变为对勾、该行文字加删除线；再次点击恢复，判定结论随文档往返后保留
- Acceptance: A5

#### Scenario: 行内强调
- **Given** 一段已选中文字
- **When** 依次施加粗体、下划线与高亮，再取消下划线
- **Then** 最终只剩粗体与高亮，未选中的文字不受影响
- Acceptance: A6

#### Scenario: 缩进边界
- **Given** 一段正文
- **When** 连续执行缩进七次，再连续减缩进七次
- **Then** 缩进停在 5 级后不再变化，减缩进停在 0 级，全程无报错
- Acceptance: A7

#### Scenario: 撤销格式命令
- **Given** 选区刚被施加粗体与下划线
- **When** 连续撤销两次并重做两次
- **Then** 两次属性依次还原并再次生效，文本内容不变
- Acceptance: A8

#### Scenario: 工具条状态联动
- **Given** 编辑区中已选中的文字为粗体
- **When** 打开键盘并移动选区到非粗体文字
- **Then** 工具条粗体按钮先显示为激活、移动后变为未激活，且点击仍作用于当前选区
- Acceptance: A9

#### Scenario: 中文输入法
- **Given** 编辑区末尾为正文段落
- **When** 使用拼音输入并在候选未确认时切换选区再确认候选
- **Then** 文本完整无丢字，段落样式保持正文，无崩溃
- Acceptance: A10

#### Scenario: Dynamic Type
- **Given** 系统字体调到最大辅助功能字号
- **When** 打开含标题、列表与图片的文档
- **Then** 文字不重叠、不截断，图片按可用宽度等比缩排
- Acceptance: A11

#### Scenario: Demo 可操作
- **Given** 启动 Demo App
- **When** 依次切换样式、施加强调、施加列表、勾选清单、缩进、撤销重做
- **Then** 每一步都即时生效；重启 App 后内容清空（Demo 不做持久化）
- Acceptance: A12

#### Scenario: 单元测试通过
- **Given** `Packages/YQEditor` 的测试目标
- **When** 在 iOS 26.5 模拟器执行 `xcodebuild test`
- **Then** 全部测试通过，覆盖段落属性往返与未知值回落、样式范围、列表编号、清单勾选往返、缩进边界、撤销重做、RTFD 往返
- Acceptance: A13

#### Scenario: 开源自述完整
- **Given** 仓库根目录
- **When** 阅读 README 与 LICENSE
- **Then** README 含 `YQEditor` 的依赖方式、最小接入示例、构建与测试命令、已知限制；LICENSE 为 MIT
- Acceptance: A14

#### Scenario: 插入图片
- **Given** 光标位于两段文字之间
- **When** 通过工具条插入一张图片
- **Then** 图片作为独立段落显示并保持宽高比，宽度不超过编辑区
- Acceptance: A15

#### Scenario: 满宽显示与删除图片
- **Given** 文档中间有一张图片
- **When** 插入图片并旋转设备，再通过文本菜单删除
- **Then** 图片始终按编辑区宽度等比铺满；删除后前后文字衔接且不残留空段落
- Acceptance: A16

#### Scenario: 图片往返
- **Given** 含一张图片的文档
- **When** 序列化为 RTFD 再载入，并将图片粘贴到同一编辑区
- **Then** 图片仍正常显示，并按当前编辑区宽度等比铺满
- Acceptance: A17

#### Scenario: 大图性能
- **Given** 一张 4000×3000 的图片
- **When** 连续插入两张并滚动与输入
- **Then** 编辑器只绘制长边不超过 1024 的缩略图，滚动与输入无卡顿，内存不随原图尺寸增长；点击后才解码原图
- Acceptance: A18

#### Scenario: SDK 与 Demo 命名统一
- **Given** 仓库根目录
- **When** 检查 Swift Package、Xcode 工程、源码导入与接入文档
- **Then** SDK 包名、库产品名、模块名、测试 target 与导入名均为 `YQEditor`，Demo target、scheme 与产物均为 `YQEditorDemo`，活跃代码与文档不再出现旧 SDK 名称
- Acceptance: A19
