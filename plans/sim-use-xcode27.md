# 用 Xcode 26.6 的 SimulatorKit 复活 sim-use（Xcode 27 下）

> **路线已修订（评审意见）**：`lycorp-jp/sim-use` 官方从 Xcode 27 Beta 4 起就正式支持，
> v0.15/v0.16 系列已处理 Resize Mode 与 HID 绑定。本机卡住的原因不是 Xcode 27 不支持，
> 而是**装的是 0.9.0 这个老版本**。所以正解是**升级 sim-use 到 0.16.x**，而不是拿
> Xcode 26.6 的 SimulatorKit 去绕过。标题里的旧说法保留仅作历史，下面正文按升级路线写。

## Context

上一轮审计修复（16 项）全部完成、26/26 测试绿，但交互验收（点图片出手柄、点工具条高亮、点清单圆点勾选）没有可跑的模拟器 UI 自动化。本机 `sim-use 0.9.0` 报：

```
Xcode 27 removed SimulatorKit; sim-use's iOS Simulator HID pipeline requires Xcode 26.x
```

核查官方仓库后确认这是**版本问题**，不是平台问题：

- 上游 README「Xcode 27 (beta)」：Xcode 27 Beta 4 起完整支持，HID 传输按 boot 自动选择；
- v0.15.0：检测 Xcode 27 的 Resize Mode，触摸/HID 绑定承载 App 的 display；
- v0.16.0（breaking）：iOS 坐标默认改为与 `ui` 输出**同一坐标系**，需要设备原生坐标时加 `--coordinate-space native`；
- v0.16.1：修 `type` 泄漏输入、iPhone Duo 截图等；
- 本机是 Homebrew tap `lycorp-jp/tap` 的 **0.9.0**（`/opt/homebrew/Cellar/sim-use/0.9.0`），最新是 **0.16.1（2026-11-19）**。

另外 `brew` 对该 tap 直接拒绝加载：`Refusing to load formula lycorp-jp/tap/sim-use from untrusted tap`（Homebrew 6 的信任机制），所以升级前要先 `brew trust`。

## Approach

**升级 sim-use，零仓库改动**（沿用上一轮确定的"只做 A / 不改 `YQEditor.xcodeproj`"约束）：

```bash
brew trust lycorp-jp/tap
brew upgrade lycorp-jp/tap/sim-use      # 或 brew install lycorp-jp/tap/sim-use
sim-use --version                        # 期望 0.16.x
```

升级后用 iOS 26.5（iPhone 17 Pro Max，`38A66F86-5C10-4A6A-BF3C-DD2F67C665D9`）复跑一遍交互能力，再跑审计的 4 个交互验收项。

不采用的两条路（记录备查）：
- `DEVELOPER_DIR=/Applications/Xcode-26.6.0.app/Contents/Developer` 绕过 —— 实测确实能让 0.9.0 跑起来（`describe-ui`、`tap --label`、`swipe`、长按+键盘全通），但那是**降级依赖旧 Xcode 的私有框架**，换机器/CI 就失效，且 0.9.0 缺新命令；
- `cua-driver` 像素点选 —— 只在升级失败时兜底。

## Files to modify

- 仅本文件 `plans/sim-use-xcode27.md`；截图落在 `/tmp`。
- **不动仓库任何源码 / 工程文件**（保持上一轮审计修复的 `git status` 不变）。

## Reuse

- 现成设备：iPhone 17 Pro Max / iOS 26.5（`38A66F86-…`）；iPhone 17 / iOS 27.2（`FB968522-…`）。
- 现成 accessibility label，可直接 `tap --label` / `tap #id` / `tap @N`：
  `FormatToolbar.swift:57,68,122`（格式菜单、B/I/U/S/荧光笔）、
  `Demo/DemoEditorView.swift:33,41`（`插入图片`、`内容检查`）、
  `RichEditorTextView` 的 `accessibilityLabel = "文本编辑区"`。
- 上一轮已验证的截图链路：`xcrun simctl io <udid> screenshot`；安装/启动：`xcrun simctl install/launch`。
- 上一轮的 `DEVELOPER_DIR` 配方原样保留在本文件历史里，升级失败时可直接回退使用。

## Steps

- [x] 1. `brew trust lycorp-jp/tap` → `brew upgrade lycorp-jp/tap/sim-use` → `sim-use --version` 确认 0.16.x。
- [x] 2. 冒烟能力矩阵（iOS 26.5，`sim-use ui` 用新命令名）：`ui` 输出 AX 树 → `tap @N` / `tap --label 插入图片` → `swipe` → `long-press` 聚焦编辑区 → 键盘输入（中文用 `paste`）→ `screenshot`。
- [x] 3. 跑审计的 4 个交互验收项并各留一张截图：
      ①点图片 → 四角缩放手柄出现；②选中文字点工具条「粗体」→ 文本变粗且按钮高亮；
      ③点清单圆点 → 该段出现删除线；④光标置于第二段首字符调「标题」→ 只有第二段变标题。
- [x] 4. 复核上一轮记录的"单击不聚焦"现象：若 0.16.x 单击即可聚焦并出光标，说明那是 0.9.0 的 HID 伪影，
      把「`UITapGestureRecognizer` 抢了 UITextView 光标手势」这条从缺陷清单撤回（不据此改代码）。
- [x] 5. 把稳定下来的最小命令序列写进本文件「验证配方」（不新增脚本文件，避免仓库改动）。

## Verification

- `sim-use --version` → `0.16.x`；`which sim-use` 指向 `/opt/homebrew/bin/sim-use`（符号链接已更新）。
- `sim-use ui --udid 38A66F86-…` 能列出 `插入图片`、`内容检查`、`文本编辑区` 三个可交互元素。
- `sim-use tap @7`（插入图片）→ 相册打开；坐标点选缩略图 → 文档里只出现一张图。
- 4 个验收项各有截图，逐张确认对应视觉结果。
- 回归不变：`cd Packages/NotesRichTextEditor && xcodebuild -scheme NotesRichTextEditor -destination 'platform=iOS Simulator,name=iPhone 17' test` 仍 26/26（本轮未改源码）。

## 风险与取舍

- `brew upgrade` 会替换全局二进制并带**坐标语义 breaking change**：0.9.0 时代脚本里的 `-x/-y` 若要设备原生坐标需加 `--coordinate-space native`；本仓库没有此类脚本，影响仅在本次冒烟命令。
- 命令面有变化（`describe-ui` → `ui`，`tap @N` 为推荐写法）；旧名是否保留不承诺，按新名字写。
- 只验证 iOS 26.5；iOS 27.2 + Resize Mode/iPhone Duo 的双显示路由本次不覆盖。
- 若升级后仍有 HID 问题，回退顺序：`--coordinate-space native` 重试 → 换 iOS 27.2 设备 → 才考虑 `DEVELOPER_DIR` 旧配方。

---

## 验证配方（0.16.0 实测，Xcode 27.2 + iOS 26.5，无需 `DEVELOPER_DIR`）

```bash
UDID=38A66F86-5C10-4A6A-BF3C-DD2F67C665D9          # iPhone 17 Pro Max / iOS 26.5

# 1) 准备：构建、装、启（走 Xcode 27 的 simctl）
xcodebuild -project YQEditor.xcodeproj -scheme YQEditor \
  -destination 'platform=iOS Simulator,name=iPhone 17' -derivedDataPath /tmp/yqbuild build
xcrun simctl boot $UDID; xcrun simctl bootstatus $UDID -b
xcrun simctl install $UDID /tmp/yqbuild/Build/Products/Debug-iphonesimulator/YQEditor.app
xcrun simctl launch  $UDID com.yq.editor.demo

# 2) 观察 → 行动 → 复核 的闭环
sim-use describe-ui --udid $UDID                 # 每次 UI 变化后重跑，刷新 @N 缓存
sim-use tap --udid $UDID @7                      # @N 别名（这里是导航栏「插入图片」）
sim-use tap --udid $UDID --label 粗体            # 按 accessibilityLabel
sim-use long-press --udid $UDID --point 220,760  # 长按 = 目前唯一能聚焦编辑区的手势
sim-use paste --udid $UDID "中文文本"            # 中文只能 paste；type 只认可映射字符
sim-use swipe --udid $UDID --start-x 220 --start-y 700 --end-x 220 --end-y 400 --duration 0.35
sim-use keyboard-state --udid $UDID              # hidden / soft
sim-use screenshot --udid $UDID --output /tmp/x.png
xcrun simctl io $UDID screenshot /tmp/y.png      # 等价，不依赖 sim-use

# 3) 只看局部，省 token（原图 3x 像素）
sips -c <高> <宽> --cropOffset <上> <左> /tmp/x.png --out /tmp/x_crop.png
```

坐标是**设备点**（440x956）；0.16.0 起 `-x/-y`、`--point` 默认与 `ui` 输出同坐标系，
要设备原生坐标时加 `--coordinate-space native`。系统相册这类远程视图 `describe-ui` 只给出
`App: YQEditor 440x956`，必须用 `--point` 点缩略图。

## 实测结果（iOS 26.5，Demo 与 SDK 均为当前 HEAD + 上轮审计修复）

| # | 验收项 | 结果 | 证据 |
|---|---|---|---|
| — | 工具链能力矩阵（ui / tap@N / tap--label / swipe / long-press / paste / screenshot / keyboard-state） | **全通** | `/tmp/s3_picker.png`、`/tmp/s4_image.png`、`/tmp/s5_paste.png` |
| — | 插入图片只插一张（复验审计 #4） | **通过** | `/tmp/s4_image.png` |
| ① | 点图片 → 四角手柄 | **不出现** | `/tmp/c_tapimage.png`（图片正常渲染，无手柄） |
| ② | 选中文字点「粗体」 | **不确定** | 长按选中后 `describe-ui` 能列出 `粗体`，但点击后文本未见变化，选区已散，无法判定 |
| ③ | 点清单圆点 → 删除线 | **未能复现操作** | 格式菜单能开（`核对清单` 可点），但段落未变成清单，后续步骤无从验证 |
| ④ | 段首调「标题」只改该段 | **阻塞** | 需要精确段首光标，而单击不放光标（见下），无法定位 |

## 顺带确证的两个运行时缺陷（下一轮修）

1. **单击编辑区不放光标**（冷启动未聚焦时）。A/B 实测：把
   `Views/RichEditorTextView.swift:38` 的 `addGestureRecognizer(makeChecklistTapGesture())`
   临时注释掉重新构建后，**单击立刻聚焦并弹出键盘**（`keyboard-state: soft`）；恢复该行又回到
   `hidden`。所以不是 sim-use 的 HID 伪影，也不是 Xcode 27 问题，而是自定义
   `UITapGestureRecognizer` 抢了 UITextView 自带的光标手势。
   修法：给该手势加 `delegate`，`gestureRecognizer(_:shouldReceive:)` 只在触点靠近清单圆点时返回
   true；或实现 `shouldRecognizeSimultaneouslyWith` 返回 true。
2. **图片获得焦点后变空白、且点不出手柄**。现象：插入后渲染正常；编辑区一旦获得焦点（长按/粘贴）
   图片区域变成等高的白块。推测 `ImageAttachment` 既设了 `contents`（PNG）又依赖
   `viewProvider`，TextKit 在重排后改走 attachment 自绘路径，`ResizableImageView` 根本没被创建。
   需在下一轮用 `NSLog`/断点确认 `ImageAttachmentViewProvider.loadView()` 的调用时机。
