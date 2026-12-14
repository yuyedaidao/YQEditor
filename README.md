# YQEditor

开源 iOS 富文本编辑器 SDK，目标是把 iPhone「备忘录」的编辑体验复刻成一个可直接接入的 Swift Package。

SDK 只负责**编辑**：文档以 `NSAttributedString` 形式进出，存哪里、怎么同步、要不要多设备，由接入方决定。

完整接入文档见 [`docs/SDK.md`](docs/SDK.md)。

## 能力

- **五种段落样式**：标题、小标题、副标题、正文、等宽样式，随 Dynamic Type 缩放。
- **四类列表**：项目符号、短划线、编号（自动延续编号）、核对清单（点击圆点勾选，勾选后加删除线并淡化）。
- **五种行内强调**：粗体、斜体、下划线、删除线、高亮标记。
- **文字颜色**：任意颜色写入 `.foregroundColor`，RTFD 往返保留，换主题/勾选清单都不会覆盖。
- **缩进**：0…5 级。
- **图文混排**：插入图片后独占一个段落，按编辑区可用宽度等比显示，可删除；编辑器通过缓存层显示缩略图，点击后通过 `onImageTap` 把压缩原图内容交给宿主异步解码。
- **系统格式工具条**：`UIToolbar` 作为 `inputAccessoryView`，胶囊由 iOS 26 的玻璃背景提供；一格一个动作（格式、核对清单、列表、减/增缩进、粗体、斜体、下划线、删除线、高亮、插图、撤销、重做），条目多于一屏时横向滑动。可以用 `toolbarItems` 只挑其中几个并决定顺序。玻璃胶囊高 48pt（容器 50pt），工具条总高 54pt，胶囊底离键盘约 6pt。
- **系统格式面板**：`UITextFormattingViewController`（iOS 18+）承载样式条、粗体/斜体/下划线/删除线、文字颜色、列表与缩进，状态跟随光标位置实时联动。
- **撤销 / 重做**：接入系统 `UndoManager`，支持摇一摇撤销。
- **中文输入法友好**：组合输入期间不打断候选，不丢字。

## 环境要求

- iOS 18.0+（iOS 26+ 自动启用原生液态玻璃工具条，iOS 18–25 自动使用系统毛玻璃胶囊降级）
- Swift 6，Xcode 16 及以上（TextKit 2）

## 接入

仓库根目录就是 Swift Package，可以直接按 URL 添加：

```swift
dependencies: [
    .package(url: "https://github.com/yuyedaidao/YQEditor.git", from: "0.1.0")
],
targets: [
    .target(name: "YourFeature", dependencies: ["YQEditor"])
]
```

Xcode 里也可以用 `File > Add Package Dependencies…` 粘贴上面的 URL。

需要跟改本地代码时，先 clone 本仓库，再改用本地路径：

```swift
dependencies: [
    .package(path: "../YQEditor")
],
targets: [
    .target(name: "YourFeature", dependencies: ["YQEditor"])
]
```

或者在 Xcode 里 `File > Add Package Dependencies… > Add Local…` 选中本仓库根目录。

## 最小示例

```swift
import SwiftUI
import PhotosUI
import YQEditor

struct MyEditor: View {
    @State private var text = NSAttributedString(string: "开始写点什么")
    @StateObject private var controller = YQEditorController()
    @State private var pickerItem: PhotosPickerItem?
    @State private var isPickerPresented = false

    var body: some View {
        YQEditorView(
            attributedText: $text,
            controller: controller,
            onInsertImageRequest: { isPickerPresented = true }
        )
        .photosPicker(isPresented: $isPickerPresented, selection: $pickerItem, matching: .images)
        .onChange(of: pickerItem) { _, item in
            Task {
                if let data = try await item?.loadTransferable(type: Data.self) {
                    // 生产环境推荐先落盘并传 `.file(fileURL)`，避免高清原图常驻内存。
                    controller.insertImage(originalData: data)
                }
            }
        }
    }
}
```

`YQEditorView` 的参数：

| 参数 | 说明 |
| --- | --- |
| `attributedText` | 文档内容双向绑定，编辑后回传最新值 |
| `controller` | 可选 `YQEditorController`，用于执行命令、插入图片、控制焦点、导出 RTFD 及订阅 `YQEditorState` |
| `theme` | 字形、配色、缩进步长与缩略图像素上限，默认 `YQEditorTheme.notes` |
| `localization` | UI 与无障碍文案配置，默认 `.system`（内置中/英文 `Bundle.module` 资源，支持任意字段覆盖） |
| `onInsertImageRequest` | 用户点工具条图片按钮时的回调，由你弹相册 |
| `onImageTap` | 用户点击正文图片时回调 `YQImageContent`；宿主可在后台按需解码原图，再展示查看器 |
| `toolbarItems` | 工具条上摆哪些 `YQEditorToolbarItem`，默认 `.allCases`（全摆，自动保序去重，空数组自动隐藏工具条） |

需要更细的控制时可以直接用内核：

```swift
let session = YQEditorSession(text: NSAttributedString(string: "正文"))
session.setTextStyle(.heading, in: NSRange(location: 0, length: 2))
session.setList(.checklist, in: NSRange(location: 0, length: 2))
session.setList(.numbered, in: NSRange(location: 0, length: 2))
session.toggleEmphasis(.highlight, in: NSRange(location: 0, length: 2))
session.indent(delta: 1, in: NSRange(location: 0, length: 2))
session.insertImage(image, at: NSRange(location: session.length, length: 0), maxWidth: 320)

let view = YQTextView(theme: .notes)
view.setDocument(session.attributedText)
```

## 持久化

SDK 不做 IO，但给了往返辅助：

```swift
let data = try YQEditorDocument.data(from: attributedText)      // 存这里
let restored = try YQEditorDocument.attributedString(from: data) // 读回来
```

存储格式是二进制 plist 容器：RTFD 本体 + 段落样式表。RTFD 只保留系统认识的行内属性与图片，段落样式由 SDK 自己补一遍，所以读回来样式和图片都不会丢。想换成自己的格式也可以，直接序列化 `NSAttributedString` 的行内属性 + `YQTextAttribute.paragraphStyle` 即可。

## 目录结构

```
Package.swift                 SDK 的包定义（仓库根即包）
Sources/YQEditor/
  Public/                  YQEditorView、YQEditorController、YQTextViewDelegate、YQEditorCommand、YQEditorLocalization
  Model/                   YQParagraphStyle、YQEditorTheme、YQParagraphEditing（纯函数）
  Core/                    YQEditorSession（编辑内核）
  Layout/                  附件、图片降采样
  Views/                   YQTextView（UIView 组合封装）、FormatToolbar、TextFormattingPanel
Tests/YQEditorTests/
Demo/
  YQEditor.xcodeproj            Demo 工程（以本地包方式引用仓库根）
  YQEditorApp.swift、DemoEditorView.swift    单页编辑器 Demo
```

编辑内核 `YQEditorSession` 与 `YQParagraphEditing` 是纯逻辑，不依赖视图；视图层只做「把触摸与键盘事件翻译成内核调用 + 把结果渲染出来」。

## 开发

```bash
# 构建 SDK（在仓库根目录）
xcodebuild -scheme YQEditor -destination 'generic/platform=iOS Simulator' build

# 跑测试
xcodebuild test -scheme YQEditor -destination 'platform=iOS Simulator,name=iPhone 17'

# 跑 Demo
xcodebuild -project Demo/YQEditor.xcodeproj -scheme YQEditorDemo \
  -destination 'platform=iOS Simulator,name=iPhone 17' build
```

## 图片性能

- 图片通过 `NSTextAttachmentViewProvider` 和 `CALayer.contents` 显示，不再走 TextKit `image(for:)` 逐帧光栅绘制。滚动时只移动已解码的缩略图。
- 图片层优先由 `NSTextAttachmentViewProvider` 托管。UIKit 偶发漏挂同一批新增附件时，编辑器只把缺失的 provider view 放入随内容滚动的兜底层，并按 TextKit fragment 几何定位；已挂载的图片不会重复叠加。
- 连续插入或从视口外插入图片时，编辑器只对新增图片段落做局部布局并自动滚入视口；不需要用户先滑动才能看到图片。
- 普通输入、粘贴、撤销和输入法提交都会触发一次视口范围的图片对账；provider view 会稳定复用，并自动恢复被 TextKit 临时摘除、隐藏或清空图层的图片，不需要再滑动一次才显示。
- 拖拽或减速滚动结束时，编辑器会对当前视口执行一次幂等补挂；滚动进入新视口也不会留下高度存在但内容空白的图片区域。
- 图片宽度随正文可用宽度变化；宽度变化只触发一次重排，不逐附件回写 `bounds` 或失效全篇布局。
- 缩略图在后台按需懒加载：仅由进入视口的图片视图按真实 `displayScale` 触发，目标像素 = min(显示宽度 × 屏幕倍率, 1024)；本地文件通过 `CGImageSourceCreateWithURL` 直接流式采样，不先将完整原图读入内存或解出完整位图。
- 缩略图管线限制最大并发解码数（默认 3），合并相同内容与目标尺寸的并发请求，视图离屏时自动取消未完成的排队/解码任务；缓存容量有界（64 项 / 64 MB）并响应系统内存警告自动释放。
- 原图通过 `YQImageDataSource`（`.file(URL)` / `.data(Data)` / `.provider(YQImageDataProvider)`）按需读取；运行期 `NSTextAttachment` 不常驻原图字节，仅在查看原图或 RTFD 导出时按需加载。
- 编辑器与 `YQEditorSession` 共享 `NSTextStorage` 单一数据源（Single Source of Truth），所有格式命令、回车、撤销均原地局部更新，输入热路径零双份拷贝；多编辑器实例隔离各自的图片视图注册表。
- 自动校正 EXIF 方向（竖拍照片不失真）并识别真实 UTI（覆盖 HEIC / HEIF / JPEG / PNG / WebP / GIF）。
- 纯滚动不会解码原图、重新生成缩略图或遍历全文档失效布局；旋转、分屏、Dynamic Type 导致宽度变化时才请求新尺寸。
- 回归测试覆盖连续插入、视口外插入、普通编辑、输入法提交，以及编辑后两张 4000×3000 图片的 40 次往返滚动；断言图片无需手动滚动即出现且不消失、缩略图生成次数不变、原图解码次数为 0，并复用同一个 `CGImage`。
- Demo 右上角「插入两张测试大图」会在后台生成两张 4000×3000 图片，用于复测滚动、内存与图片定位。

## 已知限制

- 不含绘图（PencilKit）、扫描文稿、音频/文件附件、表格、链接预览。
- 图片是块级元素，独占段落，不做文字环绕。
- 内置中（`zh-Hans`）/ 英（`en`）双语本地化资源，其他语种可通过 `YQEditorLocalization` 覆盖。
- 格式面板是系统 sheet：左右没有 iPhone 备忘录那样的 7pt 窄边距；文字颜色走系统取色器，没有备忘录那套固定 6 色。
- 工具条是一整条胶囊（`UIBarButtonItem(customView:)` + 行内 `UIScrollView`）：系统用独立 `UIBarButtonItem` 时会给每个按钮各发一块玻璃、变成一堆圆球。
- 高亮统一使用主题高亮色，面板里选择具体高亮颜色只会切换开/关。
- 字号与对齐由段落样式决定，面板里改字号/对齐不生效。
- 不提供文档存储、搜索、多设备同步。

## 许可证

MIT，见 [LICENSE](LICENSE)。
