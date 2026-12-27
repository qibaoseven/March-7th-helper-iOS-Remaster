# 三月七小助手 · iOS Remaster

把 [March7thAssistant](https://github.com/moesnow/March7thAssistant) 的云·星穹铁道自动日常完整搬到 iOS 上的独立工程。

- 原生 SwiftUI 宿主，内嵌 CPython 3.15 + March7thAssistant 完整源码、Pillow / SciPy / psutil / cv2 兼容层、Vision OCR 桥接
- iPad 复刻 macOS 控制台，iPhone 使用重新设计的紧凑界面
- 隐藏的 WKWebView 负责云游戏页面，可在设置里打开「显示隐藏网页（调试视图）」实时查看；PiP + 无声音频 + 粗定位保活
- 全链路启动/崩溃日志写入 App 的 `Documents/m7a-launch.log` 与 `Documents/m7a-stderr.log`

## 目录

| 路径 | 内容 |
|------|------|
| `ios-webview-host/` | iOS App 源码（XcodeGen `project.yml` / SwiftPM `Package.swift` / 资源 / `m7a_ios.py`） |
| `ios-native/` | iOS 原生依赖与工具链（cv2 兼容层、ncnn/PaddleOCR 模型、编译脚本） |
| `ci-inputs/` | CI 离线构建输入（CPython 3.15 分发包、iOS SDK、clang/ld64、xtool 工具、Pillow/SciPy/psutil 预编译包） |
| `ci/` | 构建脚本、March7thAssistant iOS 补丁、竞速取消脚本 |
| `.github/workflows/` | macOS 15 原生构建 + Ubuntu xtool 交叉构建 |
| `LICENSE` | 原仓库许可证 |

## CI 构建

推一下 trigger 文件即可同时触发两个平台：

```bash
date -u +"%FT%TZ build" > ci/trigger-ios-macos15.txt
date -u +"%FT%TZ build" > ci/trigger-ios-linux.txt
git commit -am "trigger ios build" && git push
```

两个 workflow 会并行构建；任意一边先构建成功后，会执行 `ci/race-cancel.sh` 通过 GitHub API 取消另一条仍在跑的任务（失败不会误杀另一条）。实测 macOS 15 runner 约 1 分钟出包，Ubuntu xtool 首次全量编译明显更慢，因此通常由 macOS 路先完成。产物推到各自分支：

- macOS 15：`ci-output-ios-macos/`（`M7AWebViewHost.ipa`、`M7AWebViewHost-dSYM.zip`、`status.txt`、`tail.txt`、`build.log.gz`、`Info.txt`、`app-verify.txt`）
- Ubuntu xtool：`ci-output-ios-linux/`（同上文件，含 `ipa-listing.txt`）

产物是**未签名** arm64 IPA（Bundle ID `top.m7a.M7AWebViewHost`，最低 iOS 17.0），用 Sideloadly / AltStore / 爱思助手等以自己的免费 Apple ID 重签后安装。

Linux 构建依赖 `ci/setup-darwin-sdk.sh` 从 `ci-inputs/` 重组 slim `darwin.artifactbundle`，并给 Swift 6.3.2 补了 `-Xcc -D__SWIFT_ATTR_SUPPORTS_SENDABLE_DECLS=1` 以兼容 iOS 26.5 SDK 的 CoreFoundation 头文件。

## 真机调试

1. 安装并首次启动后，在「文件」App → 三月七小助手 → `Documents/` 查看：
   - `m7a-launch.log`：AppDelegate / SceneDelegate / WKWebView / PythonRuntime / PyBridge / `m7a_ios.py` 全链路带毫秒时间戳日志，最后一行即最后到达阶段；`FATAL SIGNAL` 表示原生信号崩溃
   - `m7a-stderr.log`：stderr 重定向，用于捕获 CPython fatal 输出
2. 若 `m7a-launch.log` 完全不存在，说明在 `AppDelegate.init` 之前就退出了，重点查侧载重签 / 内嵌 `Python.framework` 的签名与加载。
3. 设置页打开「显示隐藏网页（调试视图）」会把隐藏的 1280×720 WKWebView 等比提到最前，顶部有「退出调试」；不影响自动化坐标。

## 本地构建（可选）

```bash
bash ci/prepare-app-inputs.sh
cd ios-webview-host
xcodegen generate && xcodebuild -project M7AWebViewHost.xcodeproj -target M7AWebViewHost \
  -configuration Release -sdk iphoneos ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build
```
