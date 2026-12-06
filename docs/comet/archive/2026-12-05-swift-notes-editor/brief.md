# Brief — Swift「备忘录」富文本编辑器 SDK

## 原始请求

> 我想基于Swift做一个开源的编辑器，这个编辑器理想的最终效果是完美复刻iPhone上的'备忘录'应用。

后续确认（用户原话）：**「主要做富文本编辑器即可，形成独立的 SDK，其他功能都由 SDK 使用者自己负责实现」**、「不做持久化与同步」、「仅 iPhone」、「Xcode App + 本地 SPM 包」、「单页编辑器 Demo」。

命名确认（用户决定）：SDK 的包名、库产品名、技术模块名与导入名统一为 **`YQEditor`**；Demo 的 target、scheme 与产物统一为 **`YQEditorDemo`**；不保留旧 SDK 名的兼容层。

## 目标

交付一个开源的 iOS 富文本编辑器 **SDK**（Swift Package **`YQEditor`**），把系统「备忘录」的**编辑区**复刻出来：段落样式、行内强调、四类列表、核对清单勾选、缩进、撤销重做、键盘格式工具条、中文输入法可用。SDK 只负责编辑体验与文档模型，不负责存储、同步、文件夹、列表页、搜索 —— 这些由 SDK 使用者实现。

附带一个可运行的**单页 Demo App**（内存数据，不做持久化）用于手验 SDK。

## 需求来源与证据

编辑器行为不是猜测，来自本机静态分析（`ipatool download com.apple.mobilenotes` + 模拟器 runtime 内未加密的私有框架）：

| 来源 | 结论 |
| --- | --- |
| `MobileNotes.app`（App Store IPA，bundle `com.apple.mobilenotes` 2.12） | App 主体是壳：Main.storyboardc + Assets.car，编辑逻辑在私有框架中 |
| `iOS 26.5.simruntime/…/PrivateFrameworks/NotesEditor.framework/NotesEditor`（15.1 MB，未加密） | 文本栈为 `ICTextController` / `ICEditingTextView` / `ICLayoutManager` / `ICTTTextStorage`；属性键为 `ICTTAttributeNameParagraphStyle`、`…Underline`、`…Strikethrough`、`…Emphasis`、`…ForegroundColor`、`…FontHints`；段落样式类型 `ICTTParagraphStyle` / `ICTTNamedStyle` / `ICTTNamedStyleIsList`；清单逻辑集中在 `ICTextController(Checklist)` |
| 同上，字体/颜色 | 字体经 `ic_preferredFontForStyle:symbolicTraits:`、`ic_preferredFontForFixedWidthTextWithContentSizeCategory:` 派生（Dynamic Type 驱动）；色板含 `notes_tint_color`、`default_body_text_color`、`notes_selection_tint_color` |
| `NotesShared.framework/zh_CN.lproj/Localizable.strings` | 段落样式名：标题 / 副标题 / 小标题 / 正文 / 等宽样式；列表：项目符号列表 / 短划线列表 / 编号列表 / 核对清单；强调：粗体 / 斜体 / 下划线 / 删除线 / 高亮标记 |
| 同上 | 清单勾选是段落级状态（`checklist, completed` / `checklist, incomplete` 无障碍值），支持拖动排序、全选完成 |

结论：复刻对象是「段落样式 + 行内强调 + 列表 + 清单」四层结构，加一个随键盘出现的格式工具条。本 change 只做这一层。

## Scope

### 平台与工程

- 仅 iPhone，iOS 26.0 起（本机 SDK 27.2，可用模拟器 iOS 26.5）。
- Swift 6，SwiftUI 外壳 + UITextView（TextKit 2）作为编辑内核。
- 零第三方依赖。

### 预期目录结构

```text
YQEditor.xcodeproj                    # Demo App 工程
Demo/
  YQEditorApp.swift                   # 单页入口
  DemoEditorView.swift                # 装配 SDK + 内存数据
Packages/YQEditor/                    # SDK（开源主体）
  Package.swift
  Sources/YQEditor/
    Public/                           # 对外 API：视图、命令、状态、主题
    Model/                            # 文档模型：段落样式、属性键、序列化
    Editor/                           # TextKit 2 内核：text storage、layout、输入
    Layout/                           # 清单圆点、列表标记绘制
    Toolbar/                          # 键盘格式工具条与状态联动
  Tests/YQEditorTests/
README.md                             # 构建、用法、路线图
LICENSE                               # MIT
```

### 必须实现的用户可见行为

1. 一个 `RichEditorView`：传入 `NSAttributedString` 即显示，输入即更新，通过绑定/回调把最新内容交还调用方；SDK 内部不落盘。
2. 五种段落样式：标题、副标题、小标题、正文、等宽；切换只作用于当前段落（或选区所覆盖的段落）。
3. 四类列表：项目符号、短划线、编号、核对清单；回车延续列表，空项回车退出列表；编号自动递增。
4. 核对清单：行首圆点可点选/取消，勾选后该行文字加删除线；勾选状态与文本一起构成文档内容。
5. 五种行内强调：粗体、斜体、下划线、删除线、高亮；可叠加、可取消。
6. 缩进/减缩进（每层 0…5 级）。
7. 撤销/重做覆盖全部格式操作与文本编辑（系统 UndoManager）。
8. 键盘上方格式工具条：显示当前选区实时的段落样式、强调与缩进状态，按钮操作即生效。
9. 中文输入法：marked text（拼音候选）期间不丢字、不打断 IME，候选确认后格式与光标位置正确。
10. Dynamic Type：字号随系统设置缩放，布局不破版。
11. 图文混排：可插入图片（相册挑选或直接给 `UIImage`），图片作为独立段落内嵌在文字之间；按编辑区可用宽度等比显示、可删除；图片随文档内容导出并在重新载入后保留；大图插入时降采样，滚动编辑不卡顿。

### 非目标（本 change 明确不做）

- 持久化、iCloud/CloudKit 同步、任何网络或磁盘写入；SDK 只处理内存中的 `NSAttributedString`。
- 文件夹、备忘录列表、搜索、标签、置顶、排序、锁定、共享协作。
- 绘图（PencilKit）、扫描文稿、音频/文件附件、表格、链接预览、Markdown 导入导出。图片在范围内，见上文第 11 条。
- 深色/浅色主题之外的视觉定制系统；iPad/macOS 布局。

## 关键决定

| 决定 | 内容 | 理由 |
| --- | --- | --- |
| 文档模型 | 对外用 `NSAttributedString`（可经 RTFD 序列化） | 用户要求性能与体验优先、不要求跨平台；这是 TextKit 原生表示，保真度与性能最高，调用方存法自选 |
| 编辑内核 | `UITextView`（TextKit 2）经 `UIViewRepresentable` 桥接 | SwiftUI 无富文本编辑能力；TextKit 2 是系统备忘录同代技术 |
| 段落样式表示 | 自定义段落属性 `ParagraphStyle`（kind + indent + checklist 状态 + 列表序号） | 与 `ICTTParagraphStyle` 结构一致，避免用正则猜标记 |
| 清单圆点 | 行首 `NSTextAttachment` 占位 + 自绘圆点，点击命中即切换 | 与系统备忘录一致的交互与排版 |
| 高亮 | `NSAttributedString.Key.backgroundColor` 映射标记色 | 与系统实现同源 |
| 图片模型 | `NSTextAttachment` + `NSTextAttachmentViewProvider`，图片数据随 RTFD 打包；插入时按长边降采样 | 与系统备忘录同为附件段落；TextKit 2 原生方案，避免自绘图片层 |
| 图片交互 | 插入后按编辑区可用宽度等比铺满，单击菜单删除 | 不给用户制造额外缩放心智，图片宽度始终跟随编辑区 |
| 工具条 | 自定义 `inputAccessoryView` | 键盘跟随、可读状态 |
| 主题 | 一个 `EditorTheme` 值类型集中管理字号/间距/色板 | 便于后续视觉校准，不散落魔法数 |
| SDK 命名 | Swift Package、库产品、模块、导入名统一为 `YQEditor`；Demo target/scheme/产物为 `YQEditorDemo`；不保留旧名兼容产品 | 与仓库和开源项目名一致，避免包名与模块名继续混用历史名称；Demo 使用独立模块名，避免与 SDK 模块 `YQEditor` 冲突 |
| 许可 | MIT | 开源默认选择，README 标注 |

## 验收项

| ID | 内容 |
| --- | --- |
| A1 | `Packages/YQEditor` 可被 `YQEditorDemo` 引用并构建通过：`xcodebuild build`（iOS 26.5 模拟器）成功。 |
| A2 | `RichEditorView` 显示传入的 `NSAttributedString`，键入后通过绑定/回调回传最新内容（含属性）。 |
| A3 | 五种段落样式（标题/副标题/小标题/正文/等宽）可切换，只影响目标段落，切换后字形与行距按主题生效。 |
| A4 | 四类列表可施加与取消；回车延续列表；空列表项回车退出；编号列表序号连续。 |
| A5 | 核对清单项可点击勾选/取消，勾选行显示删除线，状态随文档内容导出并在重新载入后保留。 |
| A6 | 粗体/斜体/下划线/删除线/高亮可施加、取消、叠加，且只影响选区。 |
| A7 | 缩进/减缩进按段落生效，范围 0…5，超出边界不报错。 |
| A8 | 撤销/重做可回退并恢复文本与格式操作。 |
| A9 | 键盘工具条随键盘出现，按钮状态与当前选区实际格式一致；点击按钮立即改变选区格式。 |
| A10 | 中文输入法 marked text 期间不丢字、不崩溃，候选确认后文本与格式正确。 |
| A11 | Dynamic Type 放大字号后编辑区排版不重叠、不截断。 |
| A12 | Demo App 单页可运行：可切换样式、强调、列表、清单、缩进、撤销重做；数据仅内存，重启清空。 |
| A13 | `Packages/YQEditor` 的单元测试覆盖样式应用、列表延续与编号、清单勾选、缩进边界、撤销重做、属性往返，`xcodebuild test` 在 iOS 26.5 模拟器通过。 |
| A14 | `README.md` 给出 `YQEditor` 的构建命令与最小接入示例，`LICENSE` 为 MIT。 |
| A15 | 可在光标处插入图片（Demo 经相册选择，SDK 经 `insertImage`），图片显示为独立段落，宽度不超过编辑区且保持原始宽高比。 |
| A16 | 图片铺满编辑区可用宽度并可删除；旋转、分屏等编辑区宽度变化后仍等比铺满，删除后文字重新排布不塌陷。 |
| A17 | 图片随 `NSAttributedString`（RTFD）往返后仍可显示，并按载入时编辑区宽度等比铺满。 |
| A18 | 插入 4000×3000 的大图后滚动与输入仍流畅（降采样上限长边 2048，主线程内存不暴涨）。 |
| A19 | 仓库中的 SDK 包名、库产品名、模块名、测试 target 与导入名统一为 `YQEditor`；Demo target、scheme 与产物统一为 `YQEditorDemo`；活跃代码与接入文档不再出现旧 SDK 名称。 |

## 已知风险

- 中文 IME + 富文本属性重排是已知易崩点，A10 必须真机/模拟器实测而非只跑单测。
- 清单圆点用 attachment 实现时，删除与复制粘贴的属性传递需专门测试。
- 图片附件与清单圆点都是 attachment，选中/删除/粘贴的属性传递需分别测试，避免互相干扰。
- 大图降采样与 RTFD 打包体积需要实测，否则文档载入会卡顿。
- 视觉细节（字号/间距）首版按系统文本样式取值，后续 change 再做视觉校准。
