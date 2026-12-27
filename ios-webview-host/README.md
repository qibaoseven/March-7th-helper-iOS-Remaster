# M7AWebViewHost（iOS 版）

从 March7thAssistant 的 macOS 宿主 `tools/macos/webview_host/main.swift` 移植出来的 iOS App：
在 iPhone / iPad 上用一个 **近乎透明的 UIWindow + WKWebView** 加载《云·星穹铁道》网页版（`https://sr.mihoyo.com/cloud/`），
注入同一份 `assets/cloud/webkit_bridge.js`，对外暴露与 macOS 宿主**完全相同**的 `127.0.0.1` + `X-M7A-Token` HTTP 控制接口。

> 只适合自签名（免费 Apple ID / 自签工具）装到自己的设备上做实验，不要上架。
> 依赖的桥接脚本来自 March7thAssistant，原项目为 GPL-3.0，本移植同样按 GPL-3.0 对待；云游戏账号风险自担。

## 目录

```
ios-webview-host/
├── project.yml                 # XcodeGen 工程描述
├── Info.plist                  # xcodegen generate 时生成
├── Package.swift               # SwiftPM 工程（xtool 在 Linux 上交叉编译用）
├── xtool.yml                   # xtool 配置（bundleID / Info.plist / 资源）
├── Support/Info.plist          # SwiftPM/xtool 构建用的 Info.plist
├── Sources/M7AWebViewHost/
│   ├── AppDelegate.swift       # @main，注册 SceneDelegate
│   ├── SceneDelegate.swift     # 读配置、起 HTTP 服务、启动宿主
│   ├── HostConfig.swift        # Documents/m7a-host-config.json 读写；session 文件
│   ├── CloudWebHost.swift      # 从 MacWebCloudHost 移植的 WKWebView 宿主（核心）
│   ├── PipBroadcaster.swift    # 画中画：AVSampleBufferDisplayLayer 内容源，喂实时进度帧 + 后台保活
│   ├── BackgroundKeepAlive.swift # 无声音频循环 + 3 公里级粗定位持续上报（两条独立的后台保活通道）
│   └── LocalControlServer.swift# 从 macOS 版原样移植的回环 HTTP 服务
└── Resources/
    └── webkit_bridge.js        # 直接复制自 assets/cloud/webkit_bridge.js，未改动
```

## 构建（免费 Apple ID 即可）

**方式 A：XcodeGen（推荐）**

```bash
brew install xcodegen
cd ios-webview-host
xcodegen generate
open M7AWebViewHost.xcodeproj
```

Xcode 里选中 target → Signing & Capabilities → 勾 Automatically manage signing，Team 选你的 Personal Team（免费 Apple ID）。
Bundle ID 改成唯一的（例如 `top.m7a.webviewhost.<你的名字>`）。手机开启开发者模式并信任开发者证书，然后 Run。

**方式 B：手工建工程**

Xcode → New Project → iOS → App（Interface 选 Storyboard 也行，随后删掉自动生成的 `ViewController.swift`、`Main.storyboard`、`AppDelegate.swift`）→
把 `Sources/` 里的 5 个 swift 文件和 `Resources/webkit_bridge.js` 拖进工程（注意勾选 Copy items if needed、target 勾选 App），
然后在 Info 里加：`UIFileSharingEnabled = YES`、`LSSupportsOpeningDocumentsInPlace = YES`、`UILaunchScreen = {}`（空字典）。
`AppDelegate` 已经带 `@main`，不需要 storyboard。

免费签名约束照旧：7 天过期、同时最多 3 个免费 App、要重新连 Mac 重签。

## 配置

首次启动会在 App 的 Documents 目录生成 `m7a-host-config.json`（在「文件」App →「我的 iPhone」→ 三月七网页宿主 里能看到，或在 Xcode → Devices → 下载容器）：

| 字段 | 默认 | 说明 |
|---|---|---|
| `mode` | `"stealth"` | `stealth` = 有头但看不见；`visible` = 正常全屏窗口（登录、调试、抓包时用） |
| `port` | `18377` | HTTP 控制端口；0 = 随机 |
| `token` | 自动生成 | `X-M7A-Token` 请求头，与 macOS 版同一套校验 |
| `url` | `https://sr.mihoyo.com/cloud/` | 首次加载地址 |
| `ephemeral` | `false` | true = 不持久化（每次要重新登录） |
| `storeUUID` | 自动生成 | `WKWebsiteDataStore(forIdentifier:)` 用，固定住登录态 |
| `stealthStrategy` | `"cover"` | `cover` = 底层窗口 alpha=1 正常渲染 + 顶层纯色 `UIWindow` 盖住（推荐）；`alpha` = 旧方案近透明窗口 |
| `coverLabel` | `""` | cover 策略时顶层遮挡窗口上的小字提示，空 = 纯黑 |
| `stealthAlpha` | `0.01` | 仅 `stealthStrategy="alpha"` 时生效 |
| `stealthWidth/Height` | `1280/720` | stealth 窗口逻辑尺寸（对齐 macOS 版 NSWindow） |
| `bindHost` | `"127.0.0.1"` | 走 USB 端口转发保持 127.0.0.1；改 `0.0.0.0` 可局域网直连（务必守住 token） |
| `dimBrightness` | `false` | stealth 时把系统亮度压到 0（会改系统亮度，切回 visible / 退出时恢复） |
| `idleExitSeconds` | `0` | >0 时：超过这么久无控制请求就 releaseAll + stopGame 并退出 |
| `pipKeepAlive` | `true` | 用画中画喂实时进度帧并保活后台（需要 `UIBackgroundModes: audio`，project.yml 已带） |
| `pipAutoStart` | `true` | 即将切后台时自动拉起画中画 |
| `pipInterval` | `1.0` | 画中画喂帧间隔（秒，最小 0.3） |
| `pipQuality` | `0.6` | 画中画截图 JPEG 质量 |
| `silentAudioKeepAlive` | `true` | 循环播放内存生成的静音 WAV（`.playback` + `.mixWithOthers`，不打断用户音乐）；需 `UIBackgroundModes: audio` |
| `locationKeepAlive` | `true` | 粗定位持续 `startUpdatingLocation` 保活；首次启动会弹定位权限，选「使用 App 时允许」后会自动请求「始终允许」 |
| `locationAccuracyMeters` | `3000` | 粗定位精度（米），默认 3 公里级 `kCLLocationAccuracyThreeKilometers`，不会拿高精度定位 |
| `locationIndicator` | `false` | 后台定位时是否显示状态栏箭头/蓝色胶囊（"始终允许"权限下可隐藏；仅"使用期间"权限时系统仍可能显示） |

改完配置是把 App 划掉重启（不是重装）。运行中的端口、token 还会写到 `m7a-host-session.json`，内容与 macOS 版字段兼容并多一个 `"platform": "ios"`。

## stealth 模式在 iOS 上是怎么做的

和 macOS 版的差异都在窗口这一层，其余全部沿用：

| | macOS 版 | 这个 iOS 版 |
|---|---|---|
| 窗口 | 无边框 `NSWindow`，`alpha=0.002`，`level=.statusBar`，`ignoresMouseEvents`，`activationPolicy=.accessory` | 两层窗口：底层 `UIWindow`（`.normal`，alpha=1，1280×720，加载 WKWebView）完全正常渲染；顶层 `coverWindow`（`.normal + 1`，纯黑，是 key window）把它整块盖住。`isIdleTimerDisabled=true` 保持亮屏。`stealthStrategy="alpha"` 可切回近透明方案 |
| 进程 | 独立可执行 `m7a-webview-host`，Python 子进程拉起，owner PID watchdog | 宿主和 UI 在同一个 App 进程里，没有子进程 / watchdog / 命令行参数；配置走 Documents |
| 防降频 | JS 里伪造 `visibilityState=visible`、`hidden=false`、`hasFocus()=true`，拦 `visibilitychange` | 完全相同的 `webkit_bridge.js`（`spoofVisibility` 默认就是开） |
| 静音 | `setBackgroundMute(true)` 静音所有 video/audio/AudioContext | 相同 |
| 指针锁 | JS 假 `requestPointerLock` / `pointerlockchange` | 相同（iOS 本来也没有鼠标指针锁） |
| 输入 | Python 调 `/eval` 执行 `window.__m7aWebKitBridge.mouseAction / keyAction / relativeMove`，全是 JS 合成事件（`isTrusted=false`） | 相同，接口一模一样 |
| 抓帧 | JS `video → canvas → toDataURL → m7frame(handler) → Swift → HTTP 二进制` | 相同 |
| 快照 | `NSImage` + `NSBitmapImageRep` PNG | `WKWebView.takeSnapshot` → `UIImage.pngData()` |
| 剪贴板 | `NSPasteboard` | `UIPasteboard`（桥接脚本自己的 30s 虚拟剪贴板照常生效） |
| 退出 | `NSApp.terminate` | cleanup 完 `exit(0)` |

**画中画保活（`pipKeepAlive`）**：App 即将切后台（`applicationWillResignActive`）时自动调 `AVPictureInPictureController.startPictureInPicture()`，
内容源是 `AVSampleBufferDisplayLayer`（iOS 15+ 的 `ContentSource(sampleBufferDisplayLayer:playbackDelegate:)`）。`PipBroadcaster` 每 `pipInterval` 秒
从 WKWebView 抓一帧（优先 `<video>` canvas 抓帧，退回 `takeSnapshot`），转成 `CVPixelBuffer` → `CMSampleBuffer` 入队，
所以 **PiP 小窗里显示的就是“清日常”的实时进度**。只要 PiP 处于激活状态、`UIBackgroundModes` 含 `audio`、`AVAudioSession` 处于活跃的 `.playback` 会话
（另外还循环播放一段内存里生成的 1 秒静音 WAV 作为保险），进程在切后台 / 锁屏后会继续存活，WKWebView 的定时器和抓帧也能继续跑。

**无声音频 + 粗定位保活（`silentAudioKeepAlive` / `locationKeepAlive`，`BackgroundKeepAlive.swift`）**：
- 无声音频：App 启动就起一个 `AVAudioPlayer` 循环播放内存生成的 1 秒静音 WAV，`AVAudioSession` 用 `.playback` + `.mixWithOthers`（不抢用户正在放的音乐），并监听 `interruptionNotification` 被电话等打断后自动恢复。对应 `UIBackgroundModes: audio`。
- 粗定位：`CLLocationManager` 设 `desiredAccuracy = kCLLocationAccuracyThreeKilometers`、`distanceFilter = kCLDistanceFilterNone`、`pausesLocationUpdatesAutomatically = false`、`allowsBackgroundLocationUpdates = true`（只有在 Info.plist 声明了 `UIBackgroundModes: location` 时才设，否则会抛异常）。首次启动弹「使用 App 时允许」，同意后自动再请求「始终允许」；`/status` 里的 `keepAliveInfo` 只暴露授权状态、精度和最近更新时间，**不返回坐标**。对应 Info.plist 的两个定位用途描述（project.yml 已写）。
- `/keepalive` 接口：`{"action":"status"|"start"|"stop"}`，可单独查看/开关这两条通道。
- 三条保活通道（画中画 / 静音音频 / 粗定位）彼此独立，可以任意叠加；静音音频和粗定位在 App 启动后立即生效，不依赖画中画。

**仍然要说清楚的边界**：
- 画中画不是“免费的后台”：用户手动关掉 PiP 小窗、或 App 被系统回收，这条通道就结束；PiP 期间屏幕上会有系统的小窗 UI，用户是看得见的（这也正好用来显示进度）。
- 定位保活依赖用户授权「始终允许」；如果只给「使用期间」，锁屏/切后台后能否续命要看系统策略，且状态栏通常会出现定位指示（`locationIndicator: true` 可明确显示）。拒绝定位时这条通道自动失效，不影响其它两条。
- 静音音频 / 画中画 / 后台定位都是系统提供的正规后台能力，不需要越狱；但 App Store 审核会关注用途（定位尤其敏感），自签自用无碍。长期锁屏挂机仍可能被系统降频/回收 WebContent，宿主记 `webContentCrashCount`，必要时 `/reload`。

## 怎么让原来的 Python 控制器连上来

macOS 版是 Python `subprocess.Popen` 一个子进程再 `WebKitHostClient(port, token)` 连它。iOS 版没有子进程，改成连接“已经在手机上跑着的 App”：

1. 手机和 Mac 连数据线，把手机上的 18377 转发到 Mac 本机 18377：
   ```bash
   pymobiledevice3 usbmux forward 18377 18377
   # 或者 libimobiledevice：iproxy 18377 18377
   ```
   （iOS 17+ 需要先完成 rppairing；免越狱、免费签名都适用。）
2. 从手机 `m7a-host-config.json` 里拿 `token`。
3. 现有代码里的 `WebKitHostClient` 可以直接用（同一套 POST + `X-M7A-Token`）：

```python
from module.game.cloud_webkit import WebKitHostClient

host = WebKitHostClient(port=18377, token="<token>")
print(host.request_json("/status"))
print(host.request_json("/probe"))

# 点一下逻辑坐标 (960, 540)：就是 macOS 版 webkit_input 发出的同一条脚本
script = ("if (!window.__m7aWebKitBridge) return JSON.stringify({ok:false});"
          "return JSON.stringify(await window.__m7aWebKitBridge.mouseAction({action:'click',x:960,y:540,durationMs:55}));")
print(host.request_json("/eval", {"script": script, "async": True}))

img, headers, err = host.request_binary("/capture", {"crop": [0, 0, 1, 1], "format": "jpeg", "quality": 0.92, "method": "2d"})

host.request_json("/pip", {"action": "status"})   # supported/possible/active/feeding/lastError
host.request_json("/pip", {"action": "start"})    # 手动拉起画中画（App 在前台时调用最稳）
host.request_json("/pip", {"action": "stop"})

host.request_json("/keepalive", {"action": "status"})  # 静音音频/粗定位是否在跑、定位授权、最近更新年龄
host.request_json("/keepalive", {"action": "stop"})    # 停掉静音音频与定位（画中画不受影响）
```

要让 `WebKitCloudSession` 整套直接用，只需把 `module/game/cloud_webkit.py` 里的 `_spawn_host()` 换成“读 token → `WebKitHostClient(port=18377, token=...)` → `/status` 握手 → `/adopt`”，并在 `is_webkit_supported_platform()` 里放行 iOS attach 模式（Python 仍跑在 Mac 上，`darwin` 判断本来就是通过的，所以实际上只要跳过 `_spawn_host` 里找可执行文件那一段）。

## 真机上最需要先验证的几件事

Linux 容器里没有 Xcode，**这份代码没有编译和上机跑过**，下面是移植时按 iOS 行为推断、必须先实测的点：

1. **先 `mode: "visible"` 跑通整条链路**：页面加载 → `/probe` 里能看到 `video.found=true`、`rvfcFrames` 在涨 → `/capture` 能拿到画面 → `mouseAction` 点击有效。visible 通了再切 stealth。
2. **cover 策略（默认）**：底层窗口 alpha=1，理论上就是完整可见渲染，`rvfcFrames` 应该正常增长；确认顶层纯黑窗口确实挡住了画面（看不到游戏）、触摸也点不到下层。如果仍想验证旧方案，把 `stealthStrategy` 改成 `"alpha"`。
3. **窗口大于屏幕**：`stealthWidth/Height=1280×720` 在多数 iPhone 上超出物理屏幕，UIWindow 允许，但页面布局/视频解码是否受影响要实测；不行就把尺寸改成屏幕尺寸。逻辑坐标不依赖这个——`webkit_bridge.js` 用 `getBoundingClientRect()` 换算 1920×1080 → client 坐标。
4. **`mediaTypesRequiringUserActionForPlayback = []` + `allowsInlineMediaPlayback = true`** 下自动播放是否放行（原版 macOS 也是这么配的，UA 也用了同一个桌面 Safari UA）。
5. **`evaluateJavaScript(_:in: frameInfo, in: .page)` 能否拿到登录 iframe**：依赖 `LOGIN_IFRAME_REGISTER_SCRIPT` 在子 frame 里 post 到 `m7loginFrame` 并带上 `message.frameInfo`，与 macOS 相同，实机用 `/status` 的 `hasLoginFrame` 验证。
6. **登录/风控**：登录态可以通过 visible 模式手动扫码获得、写入持久 store；stealth 下若触发网页自己弹的登录/验证，用 visible 模式处理。云·星穹铁道游戏层不校验 `isTrusted` 是 macOS/Android 两端生产验证过的，但登录页、验证码不在这个结论范围内。
7. **画中画保活**：先 `/pip {"action":"status"}` 看 `supported=true`、`possible` 是否变 true；再点按钮（或 `{"action":"start"}`）看 PiP 小窗是否出现实时画面；然后按 Home/锁屏，等 30 秒后再看 `/status` 的 `pipActive`、日志和画面是否还在走。常见失败原因：`isPictureInPicturePossible` 为 false（图层还没出帧 → 等 1-2 个喂帧周期）、没在 App 活跃时调用 start、Info.plist 缺 `UIBackgroundModes: audio`（project.yml 已加，手工建工程要自己补）。
8. **无声音频 + 粗定位保活**：启动后先允许定位（选「使用 App 时允许」→ 随后「始终允许」）；`/keepalive {"action":"status"}` 应看到 `silentAudioPlaying=true`、`locationUpdatesRunning=true`、`locationAuth="always"`，且每几秒 `lastLocationAge` 重置。然后切后台/锁屏 1-2 分钟，再回来查 `/status` 的 `keepAliveInfo` 与 `lastLocationAge`——如果还在更新说明两条通道生效。若 `locationAuth="notDetermined"`，检查 Info.plist 的两个定位描述和 `UIBackgroundModes: location`。
9. **调试手段**：`webView.isInspectable = true` 已打开；Mac 用 Safari → 开发 → 你的 iPhone → 选中该 WKWebView 可直接在控制台看 `document.visibilityState`、`video.paused`、`performance` 等。

---

## CI 云端构建：直接产出 IPA + dSYM（不需要 Mac）

仓库里有两个 GitHub Actions workflow，推一下对应的 trigger 文件就会编译，产物推到独立的 `ci-output-*` 分支：

| 方式 | workflow | 触发文件 | 产物分支 | 说明 |
|------|----------|----------|----------|------|
| macOS 原生（Xcode） | `.github/workflows/build-ios-macos15.yml` | `ci/trigger-ios-macos15.txt` | `ci-output-ios-macos` | macOS 15 runner + XcodeGen + `xcodebuild`（Release, arm64, 不签名）；可能排队 |
| Linux xtool（无 Mac） | `.github/workflows/build-ios-linux.yml` | `ci/trigger-ios-linux.txt` | `ci-output-ios-linux` | Swift 6.3.2 + xtool 1.26.0；用 `ci/setup-darwin-sdk.sh` 从 `ci-inputs/` 重组 slim `darwin.artifactbundle`，`xtool dev build -c release --ipa` |

触发方式：

```bash
date -u +"%FT%TZ build" > ci/trigger-ios-macos15.txt   # 同时也可改 ci/trigger-ios-linux.txt
git commit -am "trigger ios build" && git push
```

产物分支里的文件：

- `M7AWebViewHost.ipa` — **未签名**的 arm64 IPA（Bundle ID `top.m7a.M7AWebViewHost`，最低 iOS 17.0），用 Sideloadly / AltStore / 爱思助手 等以自己的免费 Apple ID 重签后即可安装；
- `M7AWebViewHost-dSYM.zip` — 对应的 dSYM 调试符号；
- `status.txt`（PASS/FAIL）、`tail.txt` / `build.log.gz`（构建日志）、`Info.txt` / `app-verify.txt`（产物校验信息）。

> 说明：CI 只负责编译出**未签名**包（GitHub runner 上没有你的签名证书）。签名这一步仍需要你本地的免费 Apple ID 工具完成。
>
> Linux 端重建 SDK 的输入：`ci-inputs/iPhoneOS26.5.sdk.zip`（SDK）、`ci-inputs/xtool-ios-tools.tar.xz`（dsymutil / llvm-lib / ld64.lld wrapper / iphoneos compat libs / OpenAppleMacrosServer）、`ci-inputs/ci-toolchain.tar.xz`（clang-24 与真正的 ld64.lld）；Swift 6.3.2 工具链与 xtool AppImage 在 workflow 里在线下载。
