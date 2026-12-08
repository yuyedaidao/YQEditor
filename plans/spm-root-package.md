# 把 YQEditor 变成仓库根 Swift Package

## Context

- 现在 manifest 在 `Packages/YQEditor/Package.swift`，`Sources/`、`Tests/` 都在这一层。
- SwiftPM 从 git URL 解析依赖时**只认仓库根目录的 `Package.swift`**，不支持"仓库内子目录"。所以第三方无法 `.package(url: "https://github.com/yuyedaidao/YQEditor.git", from: "0.1.0")`——README 说的"可直接接入的 Swift Package"只对本地路径成立。
- 文档（`README.md` 接入章节、`docs/SDK.md` §2.1 / §15）只写了 `Add Local…` 和 `.package(path:)`。
- 目标：仓库根就是可发布的 Swift Package，Demo 变成普通消费者，URL 安装成为文档首选。

## Approach

`git mv` 把包内容提到仓库根（保留历史），Xcode 工程下沉到 `Demo/`，用 `relativePath = ".."` 消费根包。落地后仓库布局：

```
YQEditor/
├── Package.swift
├── Sources/YQEditor/{Public,Model,Core,Layout,Views}/
├── Tests/YQEditorTests/
├── .swiftpm/xcode/xcshareddata/xcschemes/YQEditor.xcscheme
├── Demo/
│   ├── YQEditor.xcodeproj        ← XCLocalSwiftPackageReference relativePath = ".."
│   ├── YQEditorApp.swift
│   └── DemoEditorView.swift
├── docs/  plans/  README.md  LICENSE  AGENTS.md
```

`Package.swift` 内容不变（`swift-tools-version: 6.0`、`.iOS("26.0")`、library `YQEditor` + `YQEditorTests`），路径全走默认约定。

## Files to modify

| 文件 | 改动 |
| --- | --- |
| `Package.swift` | `Packages/YQEditor/Package.swift` → 根（内容不变） |
| `Sources/`、`Tests/`、`.swiftpm/` | 从 `Packages/YQEditor/` 上提，`Packages/` 整目录删除（含残留的 `Packages/NotesRichTextEditor/.build`） |
| `Demo/YQEditor.xcodeproj/project.pbxproj` | ①`XCLocalSwiftPackageReference.relativePath`：`Packages/YQEditor` → `..`（注释同步）；②`PBXFileSystemSynchronizedRootGroup`「Demo」`path`：`Demo` → `.`（工程现在就在被同步目录里）；③删主 group 里空的 `Packages` 子 group 及其对象 |
| `Demo/YQEditor.xcodeproj/xcshareddata/xcschemes/YQEditorDemo.xcscheme` | 随工程移动，内容不变（`ReferencedContainer = "container:YQEditor.xcodeproj"` 相对关系保持） |
| `README.md` | 「接入」改成 URL（`.package(url:…, from: "0.1.0")`）为主、本地 `Add Local…` 为备选；「目录结构」树按新布局；「开发」命令去掉 `cd Packages/YQEditor`，Demo 加 `-project Demo/YQEditor.xcodeproj` |
| `docs/SDK.md` | §2.1 改为「从 GitHub 安装」（URL + `from: "0.1.0"`），原本地路径降为 §2.2，`import` / 工程检查项顺延为 2.3 / 2.4；§15 第 957 行 `cd Packages/YQEditor` 删掉，Demo 命令加 `-project` |
| `.gitignore` | 不改（`.build/`、`DerivedData/`、`.swiftpm/*` 已有规则在根目录同样生效） |

不改：`docs/comet/archive/**`、`docs/comet/specs/**` 里对 `Packages/YQEditor` 的历史描述（规格快照，不追改）。

## Reuse

- 不需要新增任何代码或文件：只做移动 + 现有 `Package.swift` / 现有 scheme / 现有 Demo 工程。
- `docs/SDK.md` §2 已有本地接入的完整写法，改标题与代码块顺序即可，不重写文案。

## Steps

- [x] 1. `git mv` 移动 `Package.swift`、`Sources/`、`Tests/`、`.swiftpm/` 到根；`git rm -r` 清掉 `Packages/` 剩余内容
- [x] 2. 修 `Demo/YQEditor.xcodeproj/project.pbxproj` 的三处（相对路径 `..`、同步组 `path = "."`、删空 `Packages` group）
- [x] 3. 改 `README.md` 接入 / 目录结构 / 开发命令
- [x] 4. 改 `docs/SDK.md` §2 与 §15
- [x] 5. 跑 Verification 1–4
- [x] 6. 跑 Verification 5（URL 安装演练）
- [ ] 7. 提交后打 `0.1.0` tag 并推送（最后一步，执行前与你确认）

## Verification

1. 根目录 `swift package dump-package` 能解析，product 名 `YQEditor`，platform iOS 26.0。
2. 根目录 `xcodebuild -scheme YQEditor -destination 'generic/platform=iOS Simulator' build` 通过（确认 `.swiftpm` 里的共享 scheme 仍被识别）。
3. 根目录 `xcodebuild test -scheme YQEditor -destination 'platform=iOS Simulator,name=iPhone 17'` 全部通过（7 个测试文件）。
4. `xcodebuild -project Demo/YQEditor.xcodeproj -scheme YQEditorDemo -destination '…' build` 通过 —— 这一步验证 `relativePath = ".."` 和同步组 `path = "."` 都改对了。若 Xcode 对 `path = "."` 报同步组异常，兜底方案：Demo 源码下沉到 `Demo/Sources/`，同步组 `path = Sources`（不影响包本身）。
5. **URL 安装演练**（无需 push）：`git clone` 仓库到 `/tmp/yqeditor-src`，在该 clone 里 `git tag 0.1.0`；另建 `/tmp/consumer` 包，声明 `.package(url: "file:///tmp/yqeditor-src", from: "0.1.0")` 并 `import YQEditor` 调一个 API，`xcodebuild build` 通过即证明根 manifest 链路成立（file:// URL 与 https 走同一套 SwiftPM 解析逻辑）。
6. Xcode 手动开一次 `Demo/YQEditor.xcodeproj`：左侧只有一个包 `YQEditor`，Demo target 能编过，无 "missing package product"。
