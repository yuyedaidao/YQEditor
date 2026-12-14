# YQEditor SDK 使用文档

本文面向准备把 YQEditor 接入自己 App 的 iOS 开发者，覆盖安装、SwiftUI/UIKit 两种接入方式、公开 API、编辑语义、图片处理、主题、持久化、底层内核以及常见问题。

文档内容以当前仓库实现为准：

- 包名与模块名：`YQEditor`
- 最低系统：iOS 18.0（iOS 26+ 自动启用原生液态玻璃，iOS 18–25 自动毛玻璃降级）
- 语言与工具链：Swift 6，Xcode 16 及以上
- 排版引擎：TextKit 2

## 1. SDK 的职责边界

SDK 只负责“编辑”这一层：

- 输入一份 `NSAttributedString`，提供可编辑的富文本界面。
- 把用户的触摸、键盘、格式工具条操作翻译成对文档的修改。
- 把修改后的文档通过绑定或回调交还给宿主。
- 提供 RTFD 往返辅助，方便宿主自己落盘。

SDK 不负责：

- 文档存储、数据库、文件管理。
- 搜索、多设备同步、协作。
- 用户账号、权限、加密。
- 图片查看器、相册选择器（由宿主提供，SDK 只发回调）。

这样设计的好处是接入方可以继续使用现有的数据层，而不用把存储模型交给编辑器。

## 2. 安装

### 2.1 从 GitHub 安装

仓库根目录就是 Swift Package，在宿主工程的 `Package.swift` 中声明：

```swift
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "YourApp",
    platforms: [
        // 必须不低于 SDK 的最低系统版本。
        .iOS("26.0")
    ],
    dependencies: [
        .package(url: "https://github.com/yuyedaidao/YQEditor.git", from: "0.1.0")
    ],
    targets: [
        .target(
            name: "YourFeature",
            dependencies: [
                .product(name: "YQEditor", package: "YQEditor")
            ]
        )
    ]
)
```

在 Xcode 里则是 `File > Add Package Dependencies…`，粘贴上面的仓库 URL。

### 2.2 作为本地 Swift Package 接入

需要在同一台机器上跟改 SDK 源码时，先 clone 本仓库，再在 Xcode 中选择 `File > Add Package Dependencies… > Add Local…`，选中仓库根目录。

或者在宿主工程的 `Package.swift` 中声明（路径按实际情况调整）：

```swift
dependencies: [
    .package(path: "../YQEditor")
]
```

### 2.3 在代码中导入

```swift
import YQEditor
```

### 2.4 工程检查项

接入前确认：

1. 宿主 target 的 `IPHONEOS_DEPLOYMENT_TARGET` 不低于 `26.0`。
2. 使用 Swift 6 编译模式，或至少保证与包内并发标注兼容。
3. 运行在 iPhone 上，不面向 iPad/macOS。
4. 底层 `UITextView` 与工具条由 `YQTextView` 私有封装，宿主直接通过 `YQTextView` 的公开属性与 `YQTextViewDelegate` 交互即可，无需触碰底层 `inputAccessoryView` 或 `UITextViewDelegate`。

## 3. 五分钟接入（SwiftUI）

### 3.1 最小可运行版本

```swift
import SwiftUI
import YQEditor

struct EditorScreen: View {
    // 文档是唯一的数据源：编辑器修改后会回写这个绑定。
    @State private var text = NSAttributedString(string: "开始写点什么")

    var body: some View {
        NavigationStack {
            YQEditorView(attributedText: $text)
                .navigationTitle("备忘录")
                .navigationBarTitleDisplayMode(.inline)
        }
    }
}
```

`YQEditorView` 内部持有 `UITextView`，会自动获得键盘上方的格式工具条。宿主不需要手动创建工具条。

布局提示：`UIViewRepresentable` 包装的 `UITextView` 没有可用的固有高度，应该放在能铺满屏幕的容器里，或显式给高度。不要把 `YQEditorView` 直接放进一个期望“内容自增高”的 `VStack`。

### 3.2 带图片插入的完整版本

图片选择由宿主负责。推荐把相册返回的原始压缩数据交给 SDK，避免 SDK 在主线程重新编码大图。

```swift
import SwiftUI
import PhotosUI
import YQEditor

struct EditorScreen: View {
    @State private var text = NSAttributedString(string: "开始写点什么")

    // 使用 YQEditorController 驱动命令、插图、焦点、导出与状态订阅。
    @StateObject private var controller = YQEditorController()

    @State private var pickerItem: PhotosPickerItem?
    @State private var isPickerPresented = false
    @State private var viewedImage: UIImage?

    var body: some View {
        NavigationStack {
            YQEditorView(
                attributedText: $text,
                controller: controller,
                onInsertImageRequest: {
                    // 用户点工具条图片按钮时，由宿主决定图片来自相册、相机还是文件。
                    isPickerPresented = true
                },
                onImageTap: { content in
                    // 编辑器只显示缓存缩略图；原图解码由宿主决定线程和时机。
                    Task {
                        viewedImage = await Task.detached(priority: .userInitiated) {
                            content.decodedOriginalImage()
                        }.value
                    }
                }
            )
            .navigationTitle("备忘录")
            .navigationBarTitleDisplayMode(.inline)
            .photosPicker(
                isPresented: $isPickerPresented,
                selection: $pickerItem,
                matching: .images
            )
            .onChange(of: pickerItem) { _, item in
                guard let item else { return }

                Task {
                    do {
                        guard let data = try await item.loadTransferable(type: Data.self) else {
                            pickerItem = nil
                            return
                        }
                        // 生产环境推荐先落盘并传 `controller.insertImage(fileURL:)`，由 ImageIO 按需流式降采样。
                        controller.insertImage(originalData: data)
                    } catch {
                        print("读取相册图片失败：\(error)")
                    }
                    pickerItem = nil
                }
            }
            .fullScreenCover(
                isPresented: Binding(
                    get: { viewedImage != nil },
                    set: { isPresented in
                        if !isPresented { viewedImage = nil }
                    }
                )
            ) {
                if let image = viewedImage {
                    // 宿主自己实现图片查看器。
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                }
            }
        }
    }
}
```

关键点：

- 推荐将相册文件落盘后传入 `.file(URL)`，ImageIO 可直接流式读取文件头与降采样，避免多张高清原图常驻内存。
- 绑定被 SDK 消费后会异步置为 `nil`，不会在 SwiftUI 视图更新周期内触发状态修改告警。
- 工具条上的图片按钮是否出现由 `toolbarItems` 决定，而不是由图片绑定是否存在决定。
- 如果只传了图片绑定、没有传 `onInsertImageRequest`，点工具条图片按钮不会有动作；此时可以由宿主自己的按钮直接设置绑定。

## 4. `YQEditorView` API

### 4.1 初始化参数

```swift
public init(
    attributedText: Binding<NSAttributedString>,
    controller: YQEditorController? = nil,
    theme: YQEditorTheme = .notes,
    localization: YQEditorLocalization = .system,
    onInsertImageRequest: (() -> Void)? = nil,
    onImageTap: ((YQImageContent) -> Void)? = nil,
    toolbarItems: [YQEditorToolbarItem] = YQEditorToolbarItem.allCases
)
```

| 参数 | 类型 | 默认值 | 说明 |
| --- | --- | --- | --- |
| `attributedText` | `Binding<NSAttributedString>` | 必填 | 双向绑定。用户输入、格式命令、撤销、清单勾选、图片插入都会回写。外部改写绑定会替换编辑器文档。 |
| `controller` | `YQEditorController?` | `nil` | 可选控制器，用于执行命令、插入图片、控制键盘焦点、导出 RTFD 及订阅 `state` / `isFocused`。 |
| `theme` | `YQEditorTheme` | `.notes` | 颜色、字体、缩进、缩略图上限等集中配置。 |
| `localization` | `YQEditorLocalization` | `.system` | UI 与无障碍文案配置，默认按系统语言加载中/英文内置资源，支持任意覆盖。 |
| `onInsertImageRequest` | `(() -> Void)?` | `nil` | 用户点工具条图片按钮时回调。SDK 不弹相册，由宿主弹。 |
| `onImageTap` | `((YQImageContent) -> Void)?` | `nil` | 用户单击正文图片时回调原图数据源句柄。宿主可调用 `decodedOriginalImage()` 在后台按需解码。为 `nil` 时保留系统默认文本菜单行为。 |
| `toolbarItems` | `[YQEditorToolbarItem]` | `.allCases` | 工具条上显示哪些按钮，数组顺序即显示顺序（自动保序去重，传空数组时自动隐藏工具条）。 |

### 4.2 绑定回写行为

- 用户输入、格式命令、撤销/重做、清单勾选、图片插入都会触发 `attributedText` 回写。
- `setDocument`/外部绑定替换不会触发“用户编辑”回调（SwiftUI 层通过绑定感知）。
- 外部改写 `attributedText` 会调用 `setDocument`，并清空撤销栈。不要在每次输入回调里再改写绑定（例如过滤、重新拼装），否则可能打断撤销与输入法组合。
- 编辑器会记录自己刚发布的绑定值；SwiftUI 延迟到下一个更新周期再调用 `updateUIView` 时，不会把同一份内容重新整篇安装进 TextKit，从而避免重建当前视口内的图片附件。
- 如果外部内容与当前文档完全相等，SDK 会跳过重载，不会产生额外开销。

### 4.3 工具条条目

```swift
public enum YQEditorToolbarItem: String, CaseIterable, Sendable {
    case format
    case checklist
    case lists
    case indentDecrease
    case indentIncrease
    case bold
    case italic
    case underline
    case strikethrough
    case highlight
    case insertImage
    case undo
    case redo
}
```

默认 13 个全显示，超出一屏时可以横向滑动。只挑一部分：

```swift
YQEditorView(
    attributedText: $text,
    toolbarItems: [.format, .bold, .italic, .checklist, .undo, .redo]
)
```

说明：

- `lists` 是一个菜单，包含项目符号、短划线、编号、无列表；核对清单单独由 `checklist` 承担。
- `format` 打开系统格式面板（`UITextFormattingViewController`）。
- `insertImage` 只负责触发 `onInsertImageRequest`，不直接弹任何 UI。
- 不建议在数组里重复同一个条目。

## 5. UIKit 接入

如果宿主是 UIKit，可以直接使用 `YQTextView`。它继承自 `UIView` 并在内部封装私有 TextKit 2 `UITextView`，通过强类型 `YQTextViewDelegate`（全部方法有默认空实现）和轻量闭包对外提供事件回调，彻底避免外部误改底层代理、文本存储或排版引擎。

```swift
import UIKit
import YQEditor

final class EditorViewController: UIViewController, YQTextViewDelegate {
    private let editor = YQTextView(theme: .notes)

    override func viewDidLoad() {
        super.viewDidLoad()

        view.addSubview(editor)
        editor.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            editor.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            editor.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            editor.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            editor.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        // 既可接入强类型协议，也可继续使用轻量闭包（二者可并存）。
        editor.delegate = self

        // 载入初始文档。
        editor.setDocument(NSAttributedString(string: "开始写点什么"))
    }

    func textView(_ textView: YQTextView, didChangeDocument document: NSAttributedString) {
        saveDraft(document)
    }

    func textViewDidRequestInsertImage(_ textView: YQTextView) {
        presentImagePicker()
    }

    func textView(_ textView: YQTextView, didTapImage content: YQImageContent) {
        Task {
            let image = await Task.detached(priority: .userInitiated) {
                content.decodedOriginalImage()
            }.value
            presentImage(image)
        }
    }

    private func saveDraft(_ text: NSAttributedString) {
        // 只在需要时落盘；不要在这里同步执行耗时 IO。
    }

    private func presentImagePicker() {
        // 使用 UIImagePickerController 或 PHPickerViewController。
    }

    private func presentImage(_ image: UIImage?) {
        // 展示完整原图。
    }
}
```

直接插入图片：

```swift
// 本地磁盘文件：推荐（零原图内存驻留，ImageIO 流式降采样）。
editor.insertImage(fileURL: fileURL)

// 统一数据源：支持 `.file(URL)` / `.data(Data)` / `.provider(YQImageDataProvider)`。
editor.insertImage(source: .provider(customProvider))

// 原始压缩数据：避免二次编码。
editor.insertImage(originalData: data)

// 内存中的 UIImage：SDK 会编码后保存。
editor.insertImage(image)
```

`YQTextView` 的公开成员：

| 成员 | 说明 |
| --- | --- |
| `init(theme:localization:)` | 创建编辑器，默认主题 `.notes`、默认系统双语本地化。 |
| `theme` / `localization` | 运行时换肤与切换本地化文案；换肤会重刷已有文本、字号和清单圆点。 |
| `document` / `setDocument(_:)` | 读写或载入文档并规范化段落样式，同时清空撤销栈。 |
| `perform(_:)` | 执行 `YQEditorCommand`，作用于当前选区或零选区输入预设。 |
| `insertImage(source:)` / `fileURL:` / `originalData:` / `_:` | 在光标处插入图片（推荐 `.file(URL)` 或 `YQImageDataSource`）。 |
| `delegate` | 强类型 `YQTextViewDelegate` 协议，覆盖编辑生命周期、文档/状态/选区变更、插图与滚动事件。 |
| `onTextChange` / `onStateChange` / `onFocusChange` / `onInsertImageRequest` / `onImageTap` | 轻量闭包回调，可与 `delegate` 并存使用。 |
| `currentState` | 当前光标/选区对应的实时 `YQEditorState` 快照。 |
| `toolbarItems` | 运行时调整工具条条目（空数组自动隐藏键盘工具条）。 |
| `isEditable` / `isSelectable` / `selectedRange` / `scrollRangeToVisible(_:)` | 编辑开关、选区读写与滚动定位。 |
| `textContainerInset` / `contentInset` / `contentOffset` / `setContentOffset(_:animated:)` / `contentSize` / `keyboardDismissMode` / `showsVerticalScrollIndicator` / `alwaysBounceVertical` | 安全透传的文本边距与滚动控制接口。 |
| `becomeFirstResponder()` / `resignFirstResponder()` / `isFirstResponder` / `undoManager` | 转发至内部编辑区的焦点与撤销管理器接口。 |

注意：

- 在输入法组合输入期间，`perform(_:)` 和图片插入会被忽略，以避免打断候选词；中文输入法提交候选词后会自动保留段落与行内样式。
- `setDocument` 会清空撤销栈，避免撤销把上一篇文档的内容贴进来。

## 6. 文档模型与编辑语义

### 6.1 段落样式

```swift
public struct YQParagraphStyle: Hashable, Sendable {
    public enum TextStyle: String, CaseIterable, Sendable {
        case title, heading, subheading, body, monospaced
    }

    public enum ListKind: String, CaseIterable, Sendable {
        case none, bulleted, dashed, numbered, checklist
    }

    public enum ChecklistState: String, Sendable {
        case unchecked, checked
    }

    public static let maxIndentLevel = 5

    public var textStyle: TextStyle
    public var listKind: ListKind
    public var indentLevel: Int
    public var checklistState: ChecklistState?
}
```

设计要点：

- 文本样式与列表类型正交：列表项里仍然可以是标题、正文或等宽样式。
- 缩进范围是 `0...5`，超出会被夹紧。
- `checklistState` 只在 `listKind == .checklist` 时有意义，其他列表类型会被置为 `nil`。
- `YQParagraphStyle.encoded` 是稳定字符串，形如 `heading|numbered|2|-`，用于写进自定义属性键。
- `init(encoded:)` 是宽容解码：无法识别的字段逐项回退默认值，不抛错。

### 6.2 段落范围语义

段落级命令（样式、列表、缩进、清单状态）作用于“与选区相交的全部段落”。

- 零长度选区（光标）只作用于光标所在的那一段。
- 光标正好在换行符上时，属于前一段。
- 光标在下一段首字符时，只属于下一段。
- 文本以换行结尾时，末尾会保留一个空段落。

读取样式时，以段落起点为准：

```swift
let style = YQParagraphEditing.style(in: text, at: 0)
```

### 6.3 行内强调

```swift
public enum YQParagraphEditing.Emphasis: String, CaseIterable, Sendable {
    case bold, italic, underline, strikethrough, highlight
}
```

- 粗体、斜体改的是字体的 symbolic traits。
- 下划线写 `.underlineStyle`。
- 删除线写 `.strikethroughStyle`。
- 高亮写 `.backgroundColor`，颜色统一取主题的 `highlightColor`。
- 无选区（仅光标）时点击强调或颜色会直接更新 `typingAttributes`（支持“先点格式再打字”），并实时高亮工具条与格式面板按钮，不会产生空撤销记录。

### 6.4 列表行为

| 操作 | 行为 |
| --- | --- |
| 对普通段落设置列表 | 转为对应列表。 |
| 对同类型列表再次设置 | 取消列表，回到 `.none`。 |
| 从一种列表切换到另一种 | 直接替换列表类型。 |
| 在非空列表项按回车 | 延续当前列表并复用 `NSTextList`（编号连续递增）；核对清单新项为未勾选且无残留删除线。 |
| 在空列表项按回车 | 有缩进时先减少一级缩进；0 级缩进时原地退出列表并移除标记，不额外插入空行。 |
| 在标题/小标题/副标题行尾按回车 | 非列表项的新段落自动回落为 `.body` 正文；段落中间拆分保留原样式。 |
| 编号列表 | 范围内与回车延续共享同一个 `NSTextList`，保证编号连续。 |

核对清单额外行为：

- 行首圆点是 SDK 自绘的 `ChecklistAttachment`，仅点击圆点热区内才会切换勾选状态，点击行尾空白不会误触发。
- 在清单正文首字符按退格会优雅退出清单并保留正文文字（支持撤销恢复）；光标无法落入圆点前缀内部。
- 勾选后加删除线并把主题文字色改为次要色；取消勾选只移除 SDK 自己加的装饰，不会误删用户手写的删除线。
- 用户自选的文字颜色不会被勾选/取消勾选覆盖。
- 圆点和勾选装饰属于“派生显示态”，不会写进 RTFD；载入时根据段落样式重建。

### 6.5 编辑命令

```swift
public enum YQEditorCommand: Equatable, Sendable {
    case setTextStyle(YQParagraphStyle.TextStyle)
    case setList(YQParagraphStyle.ListKind)
    case toggleEmphasis(YQParagraphEditing.Emphasis)
    case setTextColor(UIColor?)   // nil 表示回到主题默认文字色
    case indent(Int)
    case insertImage
    case undo
    case redo
}
```

在 UIKit 中执行：

```swift
editor.perform(.setTextStyle(.heading))
editor.perform(.setList(.checklist))
editor.perform(.toggleEmphasis(.bold))
editor.perform(.setTextColor(.systemPurple))
editor.perform(.indent(1))
editor.perform(.insertImage) // 触发 onInsertImageRequest
editor.perform(.undo)
editor.perform(.redo)
```

命令的作用对象：

| 命令 | 作用范围 |
| --- | --- |
| `setTextStyle` | 与选区相交的段落 |
| `setList` | 与选区相交的段落 |
| `indent` | 与选区相交的段落 |
| `setTextColor` | 选区内的文字 |
| `toggleEmphasis` | 选区内的文字 |
| `insertImage` | 当前光标/选区位置 |
| `undo` / `redo` | 系统 `UndoManager` |

### 6.6 撤销与重做

- `YQTextView` 使用系统 `UndoManager`，支持摇一摇撤销。
- 每个格式命令、图片插入、清单勾选都会注册一条局部撤销记录，只保存受影响段落，不复制整篇文档。
- 撤销会恢复命令执行时的选区位置。
- `setDocument` 会清空撤销栈。
- 宿主如果在同一个 run loop 事件外连续调用 `perform`，需要自行管理 `UndoManager` 分组；正常用户交互不需要。

## 7. 图片

### 7.1 三种插入入口

| 入口 | 适用场景 | 是否重新编码 |
| --- | --- | --- |
| `imageDataToInsert` 绑定 | SwiftUI + 相册原始数据 | 否，保留原始压缩字节 |
| `imageToInsert` 绑定 | SwiftUI + 内存 `UIImage` | 是，SDK 会编码 |
| `YQTextView.insertImage(...)` | UIKit 直接调用 | 数据入口不编码，`UIImage` 入口会编码 |

行为细节：

- 图片独占一个段落；如果光标不在行首，会自动先断行。
- 图片按编辑区可用宽度等比铺满，不按原图像素宽度截断。
- 编辑器通过 view provider 和缓存缩略图显示图片；点击图片后才由宿主按需解码完整原图。
- 图片作为文本附件存在，可以像普通字符一样删除（系统文本菜单的删除、退格等）。
- 插入失败（数据损坏、无法读取图片元数据）时不会修改文档，方法返回原光标位置。

### 7.2 缩略图与性能

- 图片由 `NSTextAttachmentViewProvider` 承载，缓存位图直接绑定到 `CALayer.contents`，滚动时不再调用 TextKit 的逐帧图像绘制。
- 图片层优先由 TextKit layout fragment 托管。UIKit 偶发漏挂同一批新增附件时，编辑器只把缺失的 provider view 放入随内容滚动的兜底层，并按 fragment 几何定位；已挂载的图片不会重复叠加。
- 连续插入或从视口外插入图片时，只对新增图片段落做局部布局，并在目标不在视口内时自动滚入；不需要用户先手动滚动。
- 普通输入、粘贴、删除、撤销和输入法提交后，编辑器只在当前视口内做幂等对账；同一个附件始终复用稳定的 provider view。TextKit 若临时摘除、隐藏视图或清空图层，下一次主线程校验会直接恢复，不依赖用户滚动。
- 拖拽或减速滚动结束时，编辑器会对当前视口再执行一次幂等补挂；滚动进入新视口不会留下高度存在但内容空白的图片区域。
- 编辑区宽度变化时合并为一次布局更新，不逐附件回写 `bounds`。
- 缩略图通过 `CGImageSource` 在后台解码阶段采样，不会先解出一张完整大图。
- 目标像素 = `min(显示宽度 × 屏幕倍率, maxImageThumbnailPixelDimension)`。
- 缩略图使用 64 项 / 64 MB 的有界缓存；相同内容和目标尺寸的并发请求只生成一次。
- 原图压缩数据始终完整保存，只有在用户点击查看时才解码。
- 纯滚动不会解码原图、重建缩略图或失效全文档布局；旋转、分屏、Dynamic Type 导致宽度变化时才请求新尺寸。
- 回归测试覆盖连续插入、视口外插入、普通编辑、输入法提交，以及编辑后两张 4000×3000 图片的 40 次往返滚动；验证图片无需手动滚动即出现且不消失、缩略图生成次数不增加、原图解码次数为 0，且图片层持续复用同一 `CGImage`。
- 主题里的 `maxImagePixelDimension` 是保留的兼容字段，当前编辑器不再用它压缩原图；真正控制编辑器绘制成本的是 `maxImageThumbnailPixelDimension`。

### 7.3 点击查看原图

```swift
editor.onImageTap = { content in
    Task {
        let image = await Task.detached(priority: .userInitiated) {
            content.decodedOriginalImage()
        }.value
        showImageViewer(image)
    }
}
```

- 回调只在用户单击图片附件时触发。
- 回调不会移动光标，也不会修改文档。
- 回调参数 `YQImageContent` 持有压缩原图和元数据；`decodedOriginalImage()` 不在排版、滚动或缩略图路径中调用。
- `onImageTap` 为 `nil` 时，图片保留系统默认文本菜单行为。
- SDK 不提供图片查看器，缩放、双击、保存等交互由宿主实现。

### 7.4 载入后的图片宽度

`YQEditorDocument.attributedString(from:)` 支持传入缩略图上限：

```swift
let restored = try YQEditorDocument.attributedString(
    from: data,
    thumbnailMaxPixelDimension: 1024
)
```

载入时不会沿用序列化时的旧宽度，而是由编辑器首次布局按当前编辑区宽度重新铺满。这样换设备、旋转、分屏后图片不会错位。

## 8. 主题与 Dynamic Type

### 8.1 `YQEditorTheme`

```swift
public struct YQEditorTheme: Sendable, Equatable {
    public var backgroundColor: UIColor
    public var textColor: UIColor
    public var secondaryTextColor: UIColor
    public var tintColor: UIColor
    public var highlightColor: UIColor
    public var checklistUncheckedColor: UIColor
    public var listIndentPerLevel: CGFloat
    public var listMarkerGap: CGFloat
    public var maxImageThumbnailPixelDimension: CGFloat
}
```

默认值（`YQEditorTheme.notes`）：

| 字段 | 默认值 | 用途 |
| --- | --- | --- |
| `backgroundColor` | `.systemBackground` | 编辑区背景 |
| `textColor` | `.label` | 正文默认色 |
| `secondaryTextColor` | `.secondaryLabel` | 已勾选清单的淡化色 |
| `tintColor` | `.systemYellow` | 选中态、勾选圆点、面板强调色 |
| `highlightColor` | 35% 透明度的 yellow | 高亮背景 |
| `checklistUncheckedColor` | `.tertiaryLabel` | 未勾选圆点颜色 |
| `listIndentPerLevel` | `22` | 每级缩进宽度 |
| `listMarkerGap` | `24` | 清单文字与圆点的距离 |
| `maxImageThumbnailPixelDimension` | `1024` | 编辑器缩略图长边上限 |

自定义示例：

```swift
let theme = YQEditorTheme(
    backgroundColor: .systemBackground,
    textColor: .label,
    secondaryTextColor: .secondaryLabel,
    tintColor: .systemBlue,
    highlightColor: UIColor.systemYellow.withAlphaComponent(0.3),
    checklistUncheckedColor: .tertiaryLabel,
    listIndentPerLevel: 20,
    listMarkerGap: 22,
    maxImageThumbnailPixelDimension: 1024
)
```

### 8.2 运行时换肤

SwiftUI：

```swift
YQEditorView(attributedText: $text, theme: isDark ? darkTheme : .notes)
```

UIKit：

```swift
editor.theme = darkTheme
```

换肤会：

- 更新背景色、tint color。
- 重刷已有文字的默认颜色和字体。
- 重建清单圆点（圆点颜色烘在图片里）。
- 保留用户自选的文字颜色，不会把自定义色改成主题色。

### 8.3 Dynamic Type

- 五种文本样式都会随系统字号缩放。
- 编辑器监听 `preferredContentSizeCategory` 变化，自动重排字体。
- 图片宽度会随编辑区宽度变化重新铺满。

如果宿主自己要复用主题字体做系统格式面板，请使用 `theme.unscaledFont(for:)`，不要传 `scaledFont(for:)` 的产物：`UITextFormattingViewController` 会对预览字体再缩放一次，二次缩放会抛异常并让 App 退出。

## 9. 持久化

### 9.1 基本用法

```swift
do {
    // 保存：返回可直接落盘的 Data。
    let data = try YQEditorDocument.data(from: editor.document)
    try data.write(to: fileURL, options: .atomic)
} catch {
    // 序列化失败：通常是文档里存在无法写入 RTFD 的属性或附件。
    print("保存文档失败：\(error)")
}
```

```swift
do {
    let data = try Data(contentsOf: fileURL)
    let text = try YQEditorDocument.attributedString(from: data)
    editor.setDocument(text)
} catch {
    // 文件损坏、格式不匹配、样式表与段落数不一致都会抛错。
    print("读取文档失败：\(error)")
}
```

### 9.2 存储格式

容器是二进制 plist，包含：

| 字段 | 内容 |
| --- | --- |
| `version` | 当前为 `1` |
| `rtfd` | RTFD 字节 |
| `paragraphStyles` | 按段落顺序排列的 `YQParagraphStyle.encoded` 字符串数组 |

为什么需要旁路样式表：

- RTFD 只可靠保留系统认识的行内属性（字体、颜色、下划线、删除线、高亮、附件等）。
- 自定义段落样式键不是系统 RTFD 的一部分，必须单独保存。
- 载入时 SDK 会把段落样式表按序号写回，所以样式和图片都能往返。

容器字段名与 `version` 数值属于实现细节，后续版本可能调整。宿主应始终通过 `YQEditorDocument` 读写，不要把容器当成稳定文件格式直接解析。

### 9.3 错误与边界

- `data(from:)` 可能抛错：底层 RTFD 序列化失败。
- `attributedString(from:)` 在以下情况抛 `CocoaError(.fileReadCorruptFile)`：
  - 不是合法的 plist 容器。
  - 缺少 `rtfd` 字段。
  - 非空样式表数量与段落数量不一致（说明文件损坏或被篡改）。
- 样式表采用“宽容解码”：单个字段无法识别时回退默认值，但数量不一致会直接拒绝，避免样式静默错位到邻段。
- 清单圆点和勾选删除线是派生显示态，导出时会被剥离；载入后由 `setDocument`/`normalize` 重建。
- 因此，`YQEditorDocument.attributedString(from:)` 的结果应交给编辑器或 `YQEditorSession.setDocument`，不要直接拿去渲染后期待看到清单圆点。

### 9.4 体积与迁移

- 图片原始压缩数据会随文档保存，文档体积近似“文字 + 原图字节”。
- SDK 不做压缩、加密、分片或迁移。
- 如果宿主有自己的存储格式，可以只序列化 `NSAttributedString` 的行内属性 + `YQTextAttribute.paragraphStyle`，但需要自行处理图片附件和清单标记的重建。

## 10. 底层内核

如果宿主不需要现成的 `UITextView`，可以只用纯逻辑层。

### 10.1 `YQEditorSession`

`YQEditorSession` 是 `@MainActor` 的编辑内核，持有文档并执行全部格式命令，不依赖视图。

```swift
let session = YQEditorSession(text: NSAttributedString(string: "正文"))

session.setTextStyle(.heading, in: NSRange(location: 0, length: 2))
session.setList(.checklist, in: NSRange(location: 0, length: 2))
session.toggleChecklist(in: NSRange(location: 0, length: 1))
session.toggleEmphasis(.bold, in: NSRange(location: 0, length: 2))
session.setTextColor(.systemPurple, in: NSRange(location: 0, length: 2))
session.indent(delta: 1, in: NSRange(location: 0, length: 2))

let caret = session.insertNewline(at: NSRange(location: session.text.length, length: 0))
let imageCaret = session.insertImage(
    originalData: imageData,
    at: NSRange(location: caret, length: 0),
    maxWidth: 320
)
```

主要成员：

| 成员 | 说明 |
| --- | --- |
| `init(text:theme:contentSizeCategory:)` | 创建会话；`text` 默认空文档。 |
| `text` | 当前文档，只读引用，类型是 `NSMutableAttributedString`。 |
| `theme` | 运行时主题。 |
| `contentSizeCategory` | 用于计算字体。 |
| `style(at:)` | 读取指定位置的段落样式。 |
| `hasEmphasis(_:in:)` | 判断选区是否全部具有某种强调。 |
| `setDocument(_:)` | 替换文档并规范化段落属性与清单标记。 |
| `setDocumentWithoutNormalizing(_:)` | 替换文档但不规范化；用于输入后的同步，避免打断 IME。 |
| `normalize()` | 补齐段落属性、重建清单圆点与勾选装饰。 |
| `setTextStyle(_:in:)` | 设置段落文本样式。 |
| `setList(_:in:)` | 设置/取消列表。 |
| `toggleEmphasis(_:in:)` | 切换行内强调。 |
| `setTextColor(_:in:)` | 设置文字颜色；`nil` 回到主题默认色。 |
| `indent(delta:in:)` | 增减缩进，自动夹紧到 `0...5`。 |
| `toggleChecklist(in:)` | 切换清单勾选状态。 |
| `insertNewline(at:)` | 处理回车与列表延续，返回新光标位置。 |
| `insertImage(_:at:maxWidth:)` | 插入 `UIImage`，返回新光标位置。 |
| `insertImage(originalData:at:maxWidth:)` | 插入原始压缩数据，返回新光标位置。 |
| `replace(_:with:)` | 撤销/重做用的内容替换，不再 normalize。 |

`YQEditorSession` 自己不注册 `UndoManager`；它只记录最近一次局部改动（内部状态），由视图层组装撤销记录。纯内核使用者需要自己实现撤销。

### 10.2 `YQParagraphEditing` 纯函数

`YQParagraphEditing` 全部是对 `NSAttributedString` 的纯操作，适合在后台准备文档、做导入导出或写测试。

| 方法 | 说明 |
| --- | --- |
| `paragraphRanges(in:)` | 按段落切分；尾随换行归入所在段落，文末空段落保留。 |
| `paragraphRange(in:at:)` | 取指定位置所在段落。 |
| `paragraphRanges(in:intersecting:)` | 取与选区相交的段落；零长度选区只返回一段。 |
| `style(in:at:)` | 读取段落样式。 |
| `writableRange(for:in:)` | 计算可写段落属性的范围，不含段尾换行。 |
| `applyParagraphStyle(_:to:range:theme:)` | 写入自定义段落样式与 `NSParagraphStyle`，保留字体。 |
| `applyFont(_:to:range:theme:contentSizeCategory:)` | 按文本样式与 Dynamic Type 应用字体，保留粗体/斜体 traits。 |
| `makeParagraphStyle(for:theme:)` | 生成列表、缩进、悬挂缩进对应的 `NSParagraphStyle`。 |
| `hasEmphasis(_:in:range:)` | 判断选区是否全部具有强调。 |
| `toggle(_:in:range:theme:)` | 切换选区强调。 |

### 10.3 构造带样式的文档

从零构造文档时，段落样式和字体要一起写：

```swift
func makeDocument() -> NSAttributedString {
    let result = NSMutableAttributedString()
    let theme = YQEditorTheme.notes

    let lines: [(String, YQParagraphStyle.TextStyle)] = [
        ("标题", .title),
        ("正文第一段", .body),
        ("清单项", .body)
    ]

    for (string, textStyle) in lines {
        // 行末保留换行，确保每一行都是独立段落。
        let line = NSMutableAttributedString(string: string + "\n")
        let range = NSRange(location: 0, length: line.length)
        let style = YQParagraphStyle(textStyle: textStyle)

        // 先写字体和默认色。
        line.addAttributes(
            [
                .font: theme.font(for: textStyle, contentSizeCategory: .large),
                .foregroundColor: theme.textColor
            ],
            range: range
        )

        // 再写段落样式（自定义键 + 系统 NSParagraphStyle）。
        YQParagraphEditing.applyParagraphStyle(style, to: line, range: range, theme: theme)
        result.append(line)
    }

    return result
}
```

如果只写 `.paragraphStyle` 而不写 `YQTextAttribute.paragraphStyle`，SDK 读取时会回退成 `.body`，因为段落语义来自 SDK 自己的编码键。

### 10.4 图片与附件工具

```swift
public enum ImageDownsampler {
    public static func downsampledImage(_ image: UIImage, maxPixelDimension: CGFloat) -> UIImage
    public static func thumbnail(
        from data: Data,
        maxPixelDimension: CGFloat,
        scale: CGFloat
    ) -> UIImage?
}
```

- `downsampledImage` 用于普通 `UIImage` 的等比降采样。
- `thumbnail(from:maxPixelDimension:scale:)` 从压缩数据直接采样，适合大图。
- `ImageAttachment` 持有原图压缩数据（`originalData`）、原图像素尺寸（`pixelSize`）和不可变内容 `content`；`thumbnail` 仅用于兼容读取，实际显示由 view provider 和共享缩略图缓存驱动。
- `ChecklistAttachment` 是清单圆点附件，状态由段落样式驱动。

一般宿主不需要直接构造这两个附件；只有在自定义渲染、导入导出或测试时才需要。

## 11. 线程与生命周期

- `YQTextView`、`YQEditorController`、`YQEditorSession` 都标注了 `@MainActor`，必须在主线程使用。
- 内容变化回调、图片回调都在主线程触发。
- `YQEditorDocument` 与 `YQParagraphEditing` 没有强制 actor 隔离，但涉及 UIKit 类型（`UIFont`、`UIColor`、`NSTextAttachment`）时仍建议在主线程操作。
- 持有 `YQEditorView` 的 SwiftUI 状态不要频繁重建身份；让 `attributedText` 保持稳定绑定即可。
- UIKit 中把编辑器加入视图层级后再依赖 `undoManager`；没有窗口的视图可能没有可用的撤销管理器。

## 12. 常见问题

### 12.1 点工具条图片按钮没有反应

检查是否传了 `onInsertImageRequest`（SwiftUI）或设置了 `editor.onInsertImageRequest`（UIKit）。工具条按钮本身不会弹相册。

### 12.2 图片按钮不见了

默认 `toolbarItems` 是全部 13 个条目。如果看不到，检查是否自定义了 `toolbarItems` 并且漏掉了 `.insertImage`。

### 12.3 光标处点粗体没效果

行内强调需要选中文字。光标处点击不会改变文档，也不会为后续输入预设粗体；工具条状态只会根据光标前一个字符的既有属性刷新。需要“接下来输入也加粗”的能力时，应扩展 SDK 的 typing attributes 逻辑。

### 12.4 外部改绑定后撤销没了

外部绑定变化会走 `setDocument`，按设计清空撤销栈，避免撤销跨文档。用户输入回写不会清空撤销栈。

### 12.5 自己拼的富文本读出来都是正文

段落样式必须写 `YQTextAttribute.paragraphStyle`（值为 `YQParagraphStyle.encoded`），只写系统的 `.paragraphStyle` 不够。使用 `YQParagraphEditing.applyParagraphStyle` 可以一次写全。

### 12.6 清单圆点重复或消失

不要把清单圆点当作正文内容保存。使用 `YQEditorDocument` 导出会剥离圆点，载入后由 `setDocument` 重建。如果宿主自己序列化，需要保证圆点不被写进 RTFD，并在载入后调用 `normalize()`。

### 12.7 编号列表每次从 1 开始

连续编号的段落必须共享同一个 `NSTextList`。使用 `YQEditorSession.setList(.numbered, in:)` 设置整段范围，SDK 会复用同一个列表对象。

### 12.8 格式面板里改字号、对齐无效

这是预期行为。字号与对齐由段落样式决定，面板只接受样式、强调、颜色、列表、缩进、高亮。其他变更会被忽略。

### 12.9 高亮选颜色只切换开关

高亮统一使用主题的 `highlightColor`。面板里选择具体高亮颜色只会切换开/关，不会改成所选颜色。

### 12.10 序列化报文件损坏

`CocoaError(.fileReadCorruptFile)` 通常表示：

- 文件不是二进制 plist 容器。
- 缺少 RTFD 数据。
- 段落样式表数量与段落数不一致。

不要手工改容器里的样式数组；重新用 `YQEditorDocument.data(from:)` 导出。

### 12.11 点“格式”后 App 崩溃

如果宿主自己创建了 `UITextFormattingViewController` 的 `FormattingStyle`，预览字体必须用 `theme.unscaledFont(for:)`。传 `scaledFont(for:)` 的产物会被系统二次缩放并抛异常。

### 12.12 编辑区不能滚动

不要把 `YQTextView` 放进会拦截手势的父视图，也不要在它上面再叠加覆盖全屏的 `UITapGestureRecognizer`。SDK 内部的清单点击手势已经限定了只接收圆点区域。

## 13. 已知限制

- 不含绘图（PencilKit）、扫描文稿、音频/文件附件、表格、链接预览。
- 图片是块级元素，独占段落，不做文字环绕。
- 工具条文案目前只有中文，未做本地化表。
- 格式面板是系统 sheet，左右没有 iPhone 备忘录那样的 7pt 窄边距；文字颜色走系统取色器，没有备忘录那套固定 6 色。
- 工具条是一整条胶囊；条目多于一屏时横向滚动，不走系统“•••”溢出菜单。
- 高亮统一使用主题高亮色。
- 字号与对齐由段落样式决定，面板里改字号/对齐不生效。
- 不提供文档存储、搜索、多设备同步。
- 没有公开 API 读取当前工具条状态，也没有公开 API 主动弹出格式面板；格式面板目前只能从工具条的“格式”按钮打开。
- `YQEditorState` 是公开类型，但当前没有对外暴露读取入口，宿主不需要依赖它。

## 14. API 速查

### 14.1 公开类型

| 类型 | 用途 |
| --- | --- |
| `YQEditorView` | SwiftUI 入口。 |
| `YQTextView` | UIKit 入口（`UIView` 子类，内部封装私有 TextKit 2 `UITextView`）。 |
| `YQTextViewDelegate` | `YQTextView` 强类型事件代理协议（全部方法有默认实现）。 |
| `YQEditorController` | SwiftUI / UIKit 通用命令与状态控制器。 |
| `YQEditorCommand` | 编辑命令。 |
| `YQEditorToolbarItem` | 工具条条目。 |
| `YQEditorTheme` | 主题配置。 |
| `YQParagraphStyle` | 段落样式模型。 |
| `YQParagraphEditing` | 段落纯函数与强调枚举。 |
| `YQTextAttribute` | 自定义属性键。 |
| `YQEditorDocument` | RTFD 往返序列化。 |
| `YQEditorSession` | 无视图编辑内核。 |
| `ImageDownsampler` | 图片降采样工具。 |
| `ImageAttachment` | 图片附件。 |
| `ChecklistAttachment` | 清单圆点附件。 |
| `YQEditorState` | 内部状态快照，当前不对外读取。 |

### 14.2 最小 UIKit 代码

```swift
let editor = YQTextView(theme: .notes)
editor.setDocument(try YQEditorDocument.attributedString(from: data))
editor.onTextChange = { text in
    // 回写宿主模型或保存草稿。
}
```

### 14.3 最小 SwiftUI 代码

```swift
@State private var text = NSAttributedString(string: "正文")

YQEditorView(attributedText: $text)
```

### 14.4 持久化

```swift
let data = try YQEditorDocument.data(from: text)
let text = try YQEditorDocument.attributedString(from: data)
```

## 15. 构建与测试

构建 SDK（在仓库根目录）：

```bash
xcodebuild -scheme YQEditor -destination 'generic/platform=iOS Simulator' build
```

跑 SDK 测试：

```bash
xcodebuild test -scheme YQEditor \
  -destination 'platform=iOS Simulator,name=iPhone 17'
```

如果本机没有 `iPhone 17` 模拟器，把 `name` 换成 `xcrun simctl list devices available` 中已有的设备。

跑 Demo：

```bash
xcodebuild -project Demo/YQEditor.xcodeproj -scheme YQEditorDemo \
  -destination 'platform=iOS Simulator,name=iPhone 17' build
```

Demo 右上角“插入两张测试大图”可以生成两张 4000×3000 图片，用于验证滚动、缩略图和原图查看路径。

## 16. 相关文档

- 项目概览与能力清单：`README.md`
- 许可证：`LICENSE`
