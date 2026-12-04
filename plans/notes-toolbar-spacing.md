# 工具条与键盘的间距（复刻截图观感）

## Context

工具条已换成系统 `UIToolbar`（单条玻璃胶囊 + 行内横滑），但**胶囊紧贴键盘**，和参考截图 IMG_8125 的「浮起」观感差一截。用户原话：「改键盘一点间距都没有，很不美观，要跟一开始截图中一样才算美观」。

从参考图 IMG_8125（1290×2796 @3x）重新量的尺寸：

| 项 | 参考图 | 现在（模拟器实测） |
| --- | --- | --- |
| 胶囊高度 | ≈50pt（150px） | 38pt |
| 胶囊底到键盘顶 | ≈5pt（14px） | 0，贴合 |
| 胶囊左右留白 | ≈9pt（27px） | 7pt（够用） |
| 胶囊描边 | 1px 浅灰 | 有（系统提供） |
| 格宽 / 图标 | ≈74pt / 22pt | 74pt / 22pt ✅ |

所以两件事：**胶囊要长高到 ~50pt，下方留 ~5–6pt 透气**。形状、玻璃、描边、描边粗细都是系统给的，不要自己画。

## Approach

系统组件优先，只调两个尺寸，不引入任何自绘背景：

- 胶囊高度 = `UIBarButtonItem` 的 customView 高（实测 44pt 的工具条里胶囊只有 38pt，说明玻璃是围着 customView 画的）→ 把 customView 的 `intrinsicContentSize.height` 从 44 改成 **50**。
- 工具条（= `inputAccessoryView`）总高 = 50 + 上下各 6 = **62pt**，玻璃胶囊垂直居中 → 自然得到上下各 6pt 留白，下方就是用户要的「浮起」。
  现在 44 vs 38 已经有 3pt 空隙但看不出来，因为胶囊本来就矮；62 vs 50 的 6pt 才是截图那档。
- 左右留白保持 `horizontalInset = 7`（实测与参考 9pt 差 2pt，肉眼无差，不动）。

## Files to modify

- `Packages/NotesRichTextEditor/Sources/NotesRichTextEditor/Views/FormatToolbar.swift`
  - 常量：`capsuleHeight: CGFloat = 50`、`verticalPadding: CGFloat = 6`、`barHeight = capsuleHeight + 2 * verticalPadding`（= 62，现有 `barHeight = 44` 改掉）。
  - `init` 里 `frame` 高度用 `barHeight`。
  - 加 `override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: Self.barHeight) }` 与 `override func sizeThatFits(_ size: CGSize) -> CGSize { CGSize(width: size.width, height: Self.barHeight) }`（accessory 高度取哪个都防一遍，成本一行）。
  - `ToolbarContainer.intrinsicContentSize` 的高度从写死的 44 改成 `FormatToolbar.capsuleHeight`。
- 其余文件不动（`RichEditorTextView` 的 `inputAccessoryView` 就是工具条本身，`toolbarItems` / 面板 / 主题全不影响）。

**兜底方案（只在实测发现胶囊被拉满 62pt、没有留白时才用）**：`FormatToolbar` 保持 50pt 高，另加一个 `ToolbarHost: UIView`（高 62，透明）把工具条居中钉住，`RichEditorTextView.inputAccessoryView` 返回宿主。这一步不预做，先按上面的最小改法验，不生效再上（避免无谓代码）。

## Steps

- [x] 改 `FormatToolbar`：`capsuleHeight = 50`、`verticalPadding = 6`、`barHeight = 62`、容器高 50、补 `intrinsicContentSize` / `sizeThatFits`。
- [x] `xcodebuild -scheme YQEditor -destination 'id=010AA2D5-64A8-4957-B4BF-F47E2CAA7672' -derivedDataPath /tmp/yqdd build`，装到模拟器、点进编辑器。
- [x] 截图量：胶囊高度 ≈50pt（150px @3x）、胶囊底到键盘顶 ≈6pt（18px）、左右留白仍 ≈7pt；用 `sim-use ui` 看按钮行 y 与高确认行高变 50。
- [x] 若胶囊被拉满（间距为 0）→ 改走兜底方案，再量一次。
- [x] 横向滑动、点「格式」开面板、面板关闭后键盘回来，各复测一次（高度变化不该影响这三件事）。
- [x] `README.md` 的已知限制/实现说明补一句「胶囊 50pt、上下各 6pt 留白」；`plans/notes-toolbar-restyle.md` 追加本轮记录。
- [x] `xcodebuild test -scheme NotesRichTextEditor -destination 'id=…'` 必须 41 tests / 0 failures（纯布局改动，理论不受影响）。
- [x] 深色模式看一眼：胶囊与键盘之间留白是键盘底色，不能出现白缝/硬边。

## Verification

- 截图 `/tmp/spacing.png` 裁 `y 1650..1900` 区域，肉眼对照 `IMG_8125` 的 `y 1420..1760` 区域：胶囊高度、底下留白、左留白三处一致。
- 像素检查（python/PIL）：胶囊白底区间高 150±6px，胶囊底到键盘灰 (`RGB≈222,222,228`) 起点 18±6px。
- 回归：13 项横滑可达、格式面板开合、撤销/重做灰化、41 tests 全过。

## 风险

- 玻璃胶囊的高度到底跟 customView 还是跟工具条 bounds，只能实测确认；不生效就走兜底方案（`ToolbarHost`），代价是多一个 10 行的视图类。
- 工具条整体高了 18pt，编辑区可视高度少 18pt，属于预期内的取舍。
