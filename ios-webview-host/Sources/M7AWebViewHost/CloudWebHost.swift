import UIKit
import WebKit
import QuartzCore

// 从 tools/macos/webview_host/main.swift 移植的 iOS 版 WKWebView 宿主。
// 对外暴露与 macOS 宿主完全相同的 127.0.0.1 带令牌 HTTP 控制接口，
// 页面内注入同一份 assets/cloud/webkit_bridge.js，因此 Python 侧的点击/抓帧/校验逻辑可以原样复用。

private let HOST_VERSION = "1.0.0-ios"
let DEFAULT_CLOUD_URL = "https://sr.mihoyo.com/cloud/"
private let DEFAULT_USER_AGENT = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.6 Safari/605.1.15"
let MAX_HTTP_BODY_BYTES = 12 * 1024 * 1024

// MARK: - 登录 iframe 注册脚本（只注入子 frame，与 macOS 版一致）

// 云游戏前端会用 window.screen.width/height 作为“设备屏幕”上报并决定渲染比例。
// iPad 物理屏约 4:3（1180x820），即使 WKWebView 逻辑视口是 16:9，云游戏仍会把游戏画面
// 按 1.44:1 渲染后再塞进 1080p 流里（左右黑边），导致 1920x1080 模板全部失配。
// 这里在页面脚本执行前把 screen/outer 尺寸伪装成当前 16:9 逻辑视口。
private let SCREEN_ASPECT_SHIM_SCRIPT = """
(function () {
  'use strict';
  function vw() {
    var v = Number(window.innerWidth);
    return v > 1 ? Math.round(v) : 1920;
  }
  function vh() {
    var v = Number(window.innerHeight);
    return v > 1 ? Math.round(v) : 1080;
  }
  function landW() { return Math.max(vw(), vh()); }
  function landH() { return Math.min(vw(), vh()); }
  function def(obj, prop, getter) {
    try { Object.defineProperty(obj, prop, { configurable: true, get: getter }); } catch (_) {}
  }
  var scr = window.screen;
  if (scr) {
    def(scr, 'width', landW);
    def(scr, 'height', landH);
    def(scr, 'availWidth', landW);
    def(scr, 'availHeight', landH);
  }
  def(window, 'outerWidth', vw);
  def(window, 'outerHeight', vh);
})();
"""

private let LOGIN_IFRAME_REGISTER_SCRIPT = """
(function () {
  'use strict';
  if (window === window.top) return;
  try {
    var host = (location && location.hostname) ? location.hostname.toLowerCase() : '';
    if (!host || (host.indexOf('mihoyo.com') === -1 && host.indexOf('hoyoverse.com') === -1)) return;
  } catch (_) {
    return;
  }
  function notifyHost() {
    try {
      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.m7loginFrame) {
        window.webkit.messageHandlers.m7loginFrame.postMessage({
          href: String(location.href || ''),
          hasQrBtn: !!document.querySelector('div.qr-login-btn'),
          hasQrImg: !!document.querySelector('img.qr-loaded')
        });
      }
    } catch (_) {}
  }
  notifyHost();
  document.addEventListener('DOMContentLoaded', notifyHost);
  window.addEventListener('load', notifyHost);
})();
"""

// MARK: - HTTP Response Type

enum HTTPResponsePayload: Sendable {
    case binary(data: Data, contentType: String, headers: [String: String])
    case error(status: Int, statusText: String, message: String)

    static func json(_ obj: [String: Any]) -> HTTPResponsePayload {
        let data = (try? JSONSerialization.data(withJSONObject: obj, options: [])) ?? Data("{\"ok\":false}".utf8)
        return .binary(data: data, contentType: "application/json", headers: [:])
    }
}

// MARK: - Captured Frame Record

private struct CapturedFrame {
    let data: Data
    let format: String
    let width: Int
    let height: Int
    let sourceWidth: Int
    let sourceHeight: Int
    let rvfcFrames: Int
}

// MARK: - 承载 WKWebView 的极简控制器

final class HostRootViewController: UIViewController {
    var onLayout: (() -> Void)?
    var onExitDebug: (() -> Void)?

    private let topBar = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterialDark))
    private let titleLabel = UILabel()
    private let exitButton = UIButton(type: .system)
    private let bottomBar = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
    private let statusLabel = UILabel()

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        setupDebugChrome()
    }

    private func setupDebugChrome() {
        topBar.translatesAutoresizingMaskIntoConstraints = false
        topBar.layer.cornerRadius = 14
        topBar.layer.cornerCurve = .continuous
        topBar.clipsToBounds = true
        topBar.isHidden = true
        view.addSubview(topBar)

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.text = "调试视图 · 实时显示隐藏网页"
        titleLabel.textColor = .white
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.adjustsFontSizeToFitWidth = true
        titleLabel.minimumScaleFactor = 0.75
        topBar.contentView.addSubview(titleLabel)

        var cfg = UIButton.Configuration.filled()
        cfg.title = "退出调试"
        cfg.image = UIImage(systemName: "xmark.circle.fill")
        cfg.imagePadding = 4
        cfg.baseBackgroundColor = UIColor(white: 1.0, alpha: 0.18)
        cfg.baseForegroundColor = .white
        cfg.cornerStyle = .capsule
        cfg.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 12)
        exitButton.configuration = cfg
        exitButton.translatesAutoresizingMaskIntoConstraints = false
        exitButton.addTarget(self, action: #selector(exitTapped), for: .touchUpInside)
        topBar.contentView.addSubview(exitButton)

        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        bottomBar.layer.cornerRadius = 12
        bottomBar.layer.cornerCurve = .continuous
        bottomBar.clipsToBounds = true
        bottomBar.isHidden = true
        view.addSubview(bottomBar)

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.text = "等待任务状态…"
        statusLabel.textColor = UIColor(white: 1.0, alpha: 0.9)
        statusLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        statusLabel.numberOfLines = 2
        bottomBar.contentView.addSubview(statusLabel)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            topBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            topBar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            topBar.heightAnchor.constraint(equalToConstant: 44),

            titleLabel.leadingAnchor.constraint(equalTo: topBar.contentView.leadingAnchor, constant: 14),
            titleLabel.centerYAnchor.constraint(equalTo: topBar.contentView.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: exitButton.leadingAnchor, constant: -8),

            exitButton.trailingAnchor.constraint(equalTo: topBar.contentView.trailingAnchor, constant: -6),
            exitButton.centerYAnchor.constraint(equalTo: topBar.contentView.centerYAnchor),

            bottomBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            bottomBar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            bottomBar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),

            statusLabel.topAnchor.constraint(equalTo: bottomBar.contentView.topAnchor, constant: 8),
            statusLabel.bottomAnchor.constraint(equalTo: bottomBar.contentView.bottomAnchor, constant: -8),
            statusLabel.leadingAnchor.constraint(equalTo: bottomBar.contentView.leadingAnchor, constant: 12),
            statusLabel.trailingAnchor.constraint(equalTo: bottomBar.contentView.trailingAnchor, constant: -12),
        ])
    }

    @objc private func exitTapped() {
        onExitDebug?()
    }

    func setDebugChromeVisible(_ visible: Bool) {
        topBar.isHidden = !visible
        bottomBar.isHidden = !visible
    }

    func setDebugStatus(_ text: String) {
        statusLabel.text = text
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        onLayout?()
    }
}

// MARK: - iOS WKWebView Host Controller

@MainActor
final class IOSWebCloudHost: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandlerWithReply {
    let config: HostConfig
    let window: UIWindow
    let webView: WKWebView

    private let rootVC = HostRootViewController()
    private let coverVC = HostRootViewController()
    private let coverWindow: UIWindow
    private var coverLabel: UILabel?
    private var pip: PipBroadcaster!
    private let keepAlive = BackgroundKeepAlive()
    private let windowScene: UIWindowScene
    private var popupWindows: [(window: UIWindow, webView: WKWebView)] = []
    private let debugLogicalSize: CGSize
    private(set) var debugViewEnabled: Bool = false
    var onDebugViewChanged: ((Bool) -> Void)?

    private var currentWindowMode: String = "stealth"
    private var navCommitSeq = 0
    private var navFinishSeq = 0
    private var navErrorSeq = 0
    private var lastNavError = ""
    private var lastLoadedURL = ""
    private var startedAt = Int(Date().timeIntervalSince1970)
    private var loginFrameInfo: WKFrameInfo?
    private var pendingFrameContinuations: [String: CheckedContinuation<CapturedFrame, Error>] = [:]
    private var isQuitting = false
    private(set) var boundPort: UInt16 = 0
    private var lastControlActivity = CACurrentMediaTime()
    private var idleTimer: Timer?
    private var videoWatchdogTimer: Timer?
    private var lastVideoTime: Double = -1
    private var lastVideoRVFC: Int = -1
    private var videoStallTicks = 0
    private var videoHealthInFlight = false
    private var lastVideoHealth: [String: Any] = [:]
    private var savedBrightness: CGFloat?
    private var renderGone = false
    private var webContentCrashCount = 0
    private var isLayingOutWebView = false

    init(config: HostConfig, windowScene: UIWindowScene) {
        LaunchTrace.trace("IOSWebCloudHost.init: begin mode=\(config.mode) debug=\(config.debugView) dim=\(config.dimBrightness) pip=\(config.pipKeepAlive) audio=\(config.silentAudioKeepAlive) loc=\(config.locationKeepAlive)")
        self.config = config
        self.windowScene = windowScene
        self.currentWindowMode = (config.mode == "visible") ? "visible" : "stealth"
        self.debugViewEnabled = config.debugView
        self.debugLogicalSize = CGSize(
            width: CGFloat(max(320.0, config.stealthWidth)),
            height: CGFloat(max(240.0, config.stealthHeight))
        )

        LaunchTrace.trace("host init: WKWebViewConfiguration begin")
        let wvConfig = WKWebViewConfiguration()
        if config.ephemeral {
            wvConfig.websiteDataStore = .nonPersistent()
        } else if #available(iOS 17.0, *), let uuid = UUID(uuidString: config.storeUUID) {
            wvConfig.websiteDataStore = WKWebsiteDataStore(forIdentifier: uuid)
        } else {
            wvConfig.websiteDataStore = .default()
        }
        wvConfig.mediaTypesRequiringUserActionForPlayback = []
        wvConfig.allowsInlineMediaPlayback = true
        wvConfig.preferences.javaScriptCanOpenWindowsAutomatically = true
        wvConfig.defaultWebpagePreferences.preferredContentMode = .desktop
        // 关键：iOS 默认会把后台/非活跃的 WKWebView 内容进程挂起或节流到约 1fps。
        // 我们的保活链路（无声音频/画中画/粗定位）需要页面继续解码云游戏视频，因此关闭该调度限制。
        if #available(iOS 17.0, *) {
            wvConfig.preferences.inactiveSchedulingPolicy = .none
        }

        let ucc = WKUserContentController()
        let bridgeSource = Self.loadBridgeSource()
        if !bridgeSource.isEmpty {
            ucc.addUserScript(WKUserScript(
                source: bridgeSource,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            ))
        } else {
            NSLog("[m7a-ios-host] WARNING: webkit_bridge.js not found in bundle")
        }
        ucc.addUserScript(WKUserScript(
            source: SCREEN_ASPECT_SHIM_SCRIPT,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        ucc.addUserScript(WKUserScript(
            source: LOGIN_IFRAME_REGISTER_SCRIPT,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: false
        ))
        wvConfig.userContentController = ucc

        LaunchTrace.trace("host init: creating WKWebView")
        self.webView = WKWebView(frame: .zero, configuration: wvConfig)
        LaunchTrace.trace("host init: WKWebView created; creating UIWindows")
        self.window = UIWindow(windowScene: windowScene)
        self.coverWindow = UIWindow(windowScene: windowScene)
        super.init()
        LaunchTrace.trace("host init: super.init done")

        window.rootViewController = rootVC
        rootVC.view.backgroundColor = .black
        rootVC.view.addSubview(webView)
        webView.frame = rootVC.view.bounds
        webView.autoresizingMask = []
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        rootVC.onLayout = { [weak self] in self?.layoutWebContent() }
        rootVC.onExitDebug = { [weak self] in
            guard let self else { return }
            _ = self.setDebugViewEnabled(false)
        }
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.customUserAgent = DEFAULT_USER_AGENT
        if #available(iOS 16.4, *) {
            webView.isInspectable = true
        }
        ucc.addScriptMessageHandler(self, contentWorld: .page, name: "m7frame")
        ucc.addScriptMessageHandler(self, contentWorld: .page, name: "m7loginFrame")

        // 顶层遮挡窗口：cover 策略下，WKWebView 所在的底层窗口保持 alpha=1 正常渲染，
        // 由这个 normal+1 层级的纯色 UIWindow 把画面盖住；它同时是 key window，阻止触摸落到下层。
        coverWindow.rootViewController = coverVC
        coverVC.view.backgroundColor = .black
        coverWindow.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 1)
        coverWindow.isHidden = true
        if !config.coverLabel.isEmpty {
            let label = UILabel()
            label.text = config.coverLabel
            label.textColor = UIColor(white: 1.0, alpha: 0.35)
            label.font = .systemFont(ofSize: 13, weight: .regular)
            label.textAlignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false
            coverVC.view.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: coverVC.view.centerXAnchor),
                label.bottomAnchor.constraint(equalTo: coverVC.view.safeAreaLayoutGuide.bottomAnchor, constant: -24),
            ])
            coverLabel = label
        }

        // 画中画：AVSampleBufferDisplayLayer 挂在 webView 下面一层（用户看不见），定时喂 webView 的实时帧。
        LaunchTrace.trace("host init: PipBroadcaster init begin")
        pip = PipBroadcaster(host: self)
        LaunchTrace.trace("host init: PipBroadcaster created; attach")
        pip.attach(to: rootVC.view)

        // 保持亮屏，防止前台自动锁屏（iOS 切后台仍然会被系统挂起，隐形模式必须保持 App 在前台）
        UIApplication.shared.isIdleTimerDisabled = true
        LaunchTrace.trace("host init: setWindowMode begin")
        _ = setWindowMode(currentWindowMode, fullscreen: config.fullscreen)
        LaunchTrace.trace("host init: setWindowMode done")
        if config.pipKeepAlive {
            LaunchTrace.trace("host init: pip.enable begin")
            pip.enable(autoStart: config.pipAutoStart)
            LaunchTrace.trace("host init: pip.enable done")
        }
        // 无声音频 + 粗定位保活（与画中画独立，可叠加）
        LaunchTrace.trace("host init: keepAlive.start begin")
        keepAlive.start(config: config)
        LaunchTrace.trace("host init: keepAlive.start done")
        beginIdleWatch()
        beginVideoWatchdog()
        LaunchTrace.trace("IOSWebCloudHost.init: complete")
    }

    private static func loadBridgeSource() -> String {
        if let path = Bundle.main.path(forResource: "webkit_bridge", ofType: "js"),
           let source = try? String(contentsOfFile: path, encoding: .utf8) {
            return source
        }
        return ""
    }

    // MARK: - Lifecycle

    func start() {
        LaunchTrace.trace("host.start -> navigate url=\(config.url)")
        _ = navigate(urlString: config.url)
    }

    func setBoundPort(_ port: UInt16) {
        boundPort = port
        persistSessionFile()
    }

    func recordActivity() {
        lastControlActivity = CACurrentMediaTime()
    }

    private func beginIdleWatch() {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.isQuitting, self.config.idleExitSeconds > 0 else { return }
                let idle = CACurrentMediaTime() - self.lastControlActivity
                if idle >= self.config.idleExitSeconds {
                    NSLog("[m7a-ios-host] idle for %.0fs, stopping cloud game and quitting", idle)
                    self.gracefulQuit(stopCloudGame: true)
                }
            }
        }
    }

    private func beginVideoWatchdog() {
        videoWatchdogTimer?.invalidate()
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.checkVideoHealth() }
        }
        RunLoop.main.add(t, forMode: .common)
        videoWatchdogTimer = t
    }

    /// 每秒读取一次页面 <video> 的健康状态：暂停或 currentTime 连续 2 秒不前进时自动解冻。
    /// 同时 evaluateJavaScript 本身也会唤醒被 iOS 节流的 WebContent 进程。
    private func checkVideoHealth() async {
        guard !videoHealthInFlight else { return }
        videoHealthInFlight = true
        defer { videoHealthInFlight = false }
        let script = """
        (function(){
          try {
            var b = window.__m7aWebKitBridge;
            if (!b || typeof b.streamHealth !== 'function') return JSON.stringify({ok:false, reason:'no_bridge'});
            return JSON.stringify(b.streamHealth());
          } catch (e) { return JSON.stringify({ok:false, error:String(e)}); }
        })()
        """
        let health = await evalJS(script)
        lastVideoHealth = health
        guard (health["ok"] as? Bool) == true else { videoStallTicks = 0; return }
        let paused = (health["paused"] as? Bool) ?? false
        let nowTime = (health["currentTime"] as? NSNumber)?.doubleValue ?? 0
        let nowRVFC = (health["rvfcFrames"] as? NSNumber)?.intValue ?? -1
        if paused {
            videoStallTicks += 1
            if videoStallTicks >= 2 {
                NSLog("[m7a-ios-host] video paused at %.2fs, resuming", nowTime)
                _ = await resumeVideoForBackground()
                videoStallTicks = 0
            }
            lastVideoTime = nowTime
            lastVideoRVFC = nowRVFC
            return
        }
        // 云游戏用的是实时流：MediaStream 的 currentTime 可能永远是 0，
        // 但 rVFC 帧计数在前进。只看 currentTime 会把正常播放误判为卡死，
        // 反而每 2 秒 pause→play 一次把流打断。两者都不动才算真的冻结。
        let timeMoved = lastVideoTime < 0 || abs(nowTime - lastVideoTime) >= 0.01
        let rvfcMoved = nowRVFC < 0 || lastVideoRVFC < 0 || nowRVFC != lastVideoRVFC
        if lastVideoTime >= 0 && !timeMoved && !rvfcMoved {
            videoStallTicks += 1
            if videoStallTicks >= 2 {
                NSLog("[m7a-ios-host] video stalled at %.2fs (rvfc=%d), reviving", nowTime, nowRVFC)
                _ = await reviveVideoForBackground()
                videoStallTicks = 0
            }
        } else {
            videoStallTicks = 0
        }
        lastVideoTime = nowTime
        lastVideoRVFC = nowRVFC
    }

    func applicationDidBecomeActive() {
        if debugViewEnabled {
            applyDebugPresentation()
        } else if currentWindowMode == "stealth" {
            _ = setWindowMode("stealth")
        }
        // 回到前台时兜底：静音播放若被系统中断过，重新拉起来
        if config.silentAudioKeepAlive && !keepAlive.silentAudioPlaying {
            keepAlive.start(config: config)
        }
        // 从后台回来时内联 <video> 可能处于「未暂停但冻结」状态，需要 pause→play 重新拉起解码。
        kickVideoPlayback(after: 0.25)
    }

    func applicationWillResignActive() {
        NSLog("[m7a-ios-host] resign active")
        // 即将切后台：先把画中画拉起来（startPictureInPicture 只能在 App 仍处于活跃状态时调用）。
        // 不再限制 currentWindowMode：即使处于可见窗口/调试视图，后台保活与画中画进度同样需要。
        if config.pipKeepAlive && config.pipAutoStart {
            _ = pip.start()
        }
    }

    func applicationDidEnterBackground() {
        // 注意：后台不要做 pause→play 之类的强解冻，WebKit 在后台可能拒绝无手势 play()，一旦被暂停会永久卡住。
        NSLog("[m7a-ios-host] backgrounded (renderGone=%@ pipActive=%@)", renderGone ? "true" : "false", pip.isActive ? "true" : "false")
    }

    // MARK: - 视频播放唤醒（后台/切回前台/调试视图）

    /// 让页面主动唤醒云游戏 <video>：pause→play 可修复 WebKit 后台恢复后的「假播放但冻结」。
    @discardableResult
    func reviveVideoForBackground() async -> [String: Any] {
        let script = """
        (function(){
          try {
            var b = window.__m7aWebKitBridge;
            if (!b) return JSON.stringify({ok:false, reason:'no_bridge'});
            if (typeof b.reviveVideo === 'function') return JSON.stringify(b.reviveVideo());
            if (typeof b.resumeVideoIfPaused === 'function') return JSON.stringify(b.resumeVideoIfPaused());
            return JSON.stringify({ok:false, reason:'no_method'});
          } catch (e) { return JSON.stringify({ok:false, error:String(e)}); }
        })()
        """
        return await evalJS(script, timeout: 1.8)
    }

    /// 只解冻「已暂停」的视频，不做主动 pause；后台调用更安全。
    @discardableResult
    func resumeVideoForBackground() async -> [String: Any] {
        let script = """
        (function(){
          try {
            var b = window.__m7aWebKitBridge;
            if (!b) return JSON.stringify({ok:false, reason:'no_bridge'});
            if (typeof b.resumeVideoIfPaused === 'function') return JSON.stringify(b.resumeVideoIfPaused());
            return JSON.stringify({ok:false, reason:'no_method'});
          } catch (e) { return JSON.stringify({ok:false, error:String(e)}); }
        })()
        """
        return await evalJS(script, timeout: 1.5)
    }

    func kickVideoPlayback(after delay: Double = 0.0) {
        Task { @MainActor in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            _ = await self.reviveVideoForBackground()
        }
    }

    // MARK: - Session file

    func persistSessionFile() {
        guard boundPort > 0 else { return }
        let payload: [String: Any] = [
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "port": Int(boundPort),
            "token": config.token,
            "headless": currentWindowMode == "stealth",
            "windowMode": currentWindowMode,
            "debugView": debugViewEnabled,
            "profileKey": "ios-webkit",
            "storeUuid": config.storeUUID,
            "ephemeral": config.ephemeral,
            "ownerPid": 0,
            "platform": "ios",
            "startedAt": startedAt,
        ]
        HostFiles.writeJSONAtomically(payload, to: HostConfig.sessionFileURL)
    }

    // MARK: - Window Mode

    private func dimScreen() {
        if savedBrightness == nil {
            savedBrightness = UIScreen.main.brightness
        }
        UIScreen.main.brightness = 0.0
    }

    private func restoreBrightness() {
        if let saved = savedBrightness {
            UIScreen.main.brightness = saved
            savedBrightness = nil
        }
    }

    @discardableResult
    func setWindowMode(_ mode: String, fullscreen: Bool? = nil) -> [String: Any] {
        let target = (mode == "stealth") ? "stealth" : "visible"
        LaunchTrace.trace("setWindowMode(\(mode)) debug=\(debugViewEnabled) current=\(currentWindowMode)")
        currentWindowMode = target
        if debugViewEnabled {
            // 调试视图优先：保持页面 1280×720 逻辑尺寸，只把宿主窗口提到主线 UI 之上。
            applyDebugPresentation()
            return status()
        }
        applyNormalWindowMode(target)
        return status()
    }

    private func applyNormalWindowMode(_ target: String) {
        switch target {
        case "stealth":
            currentWindowMode = "stealth"
            closeAllPopups()
            restoreBrightness()
            rootVC.setDebugChromeVisible(false)
            let useAlpha = (config.stealthStrategy == "alpha")
            window.isHidden = false
            window.makeKeyAndVisible()
            window.frame = CGRect(
                x: 0,
                y: 0,
                width: CGFloat(config.stealthWidth),
                height: CGFloat(config.stealthHeight)
            )
            window.isUserInteractionEnabled = false
            window.backgroundColor = .black
            if useAlpha {
                // 备选（macOS 同款）：近透明窗口，靠 alpha 隐藏。
                coverWindow.isHidden = true
                window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue - 1)
                window.alpha = CGFloat(max(0.001, min(1.0, config.stealthAlpha)))
            } else {
                // 默认 cover 策略：底层窗口 alpha=1 完全正常渲染，由顶层纯色 UIWindow 挡住画面。
                window.windowLevel = .normal
                window.alpha = 1.0
                coverWindow.frame = windowScene.coordinateSpace.bounds
                coverWindow.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 1)
                coverWindow.isHidden = false
                coverWindow.makeKeyAndVisible()
            }
            if config.dimBrightness {
                dimScreen()
            }
            Task { @MainActor in
                _ = await self.evalJS("window.__m7aWebKitBridge && window.__m7aWebKitBridge.setBackgroundMute(true)")
            }

        default:
            currentWindowMode = "visible"
            rootVC.setDebugChromeVisible(false)
            coverWindow.isHidden = true
            restoreBrightness()
            window.windowLevel = .normal
            window.isHidden = false
            window.makeKeyAndVisible()
            window.frame = windowScene.coordinateSpace.bounds
            window.alpha = 1.0
            window.isUserInteractionEnabled = true
            Task { @MainActor in
                _ = await self.evalJS("window.__m7aWebKitBridge && window.__m7aWebKitBridge.setBackgroundMute(false)")
            }
        }

        window.layoutIfNeeded()
        layoutWebContent()
        persistSessionFile()
        LaunchTrace.trace("applyNormalWindowMode(\(target)) complete frame=\(window.frame) bounds=\(rootVC.view.bounds)")
        if target == "visible" || debugViewEnabled {
            kickVideoPlayback(after: 0.2)
        }
    }

    // MARK: - Debug View（把隐藏网页重新显示给用户）

    /// 把被遮挡的 WKWebView 提到主界面窗口之上并等比缩放显示。
    /// 页面本身始终保持 stealthWidth×stealthHeight（默认 1280×720）的逻辑尺寸，
    /// 只改变显示变换，不改变 JS 视口与自动化坐标，因此不会打断正在执行的任务。
    @discardableResult
    func setDebugViewEnabled(_ enabled: Bool, notify: Bool = true) -> [String: Any] {
        if debugViewEnabled != enabled {
            debugViewEnabled = enabled
            if enabled {
                applyDebugPresentation()
            } else {
                applyNormalWindowMode(currentWindowMode)
            }
            LaunchTrace.trace("debugView -> \(enabled ? "enabled" : "disabled")")
            NSLog("[m7a-ios-host] debug view %@", enabled ? "enabled" : "disabled")
        } else if enabled {
            applyDebugPresentation()
        }
        if notify {
            onDebugViewChanged?(enabled)
        }
        return status()
    }

    private func applyDebugPresentation() {
        closeAllPopups()
        coverWindow.isHidden = true
        restoreBrightness()
        window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.normal.rawValue + 3)
        window.frame = windowScene.coordinateSpace.bounds
        window.alpha = 1.0
        window.isHidden = false
        window.isUserInteractionEnabled = true
        window.makeKeyAndVisible()
        rootVC.setDebugChromeVisible(true)
        rootVC.view.setNeedsLayout()
        rootVC.view.layoutIfNeeded()
        layoutWebContent()
        window.layoutIfNeeded()
        persistSessionFile()
        Task { @MainActor in
            _ = await self.evalJS("window.__m7aWebKitBridge && window.__m7aWebKitBridge.setBackgroundMute(false)")
        }
        kickVideoPlayback(after: 0.2)
    }

    private func layoutWebContent() {
        guard !isLayingOutWebView else { return }
        let bounds = rootVC.view.bounds
        guard bounds.width > 1, bounds.height > 1 else { return }
        isLayingOutWebView = true
        defer { isLayingOutWebView = false }
        if debugViewEnabled {
            webView.transform = .identity
            webView.frame = CGRect(origin: .zero, size: debugLogicalSize)
            let safe = rootVC.view.safeAreaInsets
            let topReserve = safe.top + 60
            let bottomReserve = safe.bottom + 56
            let availW = max(1, bounds.width - 24)
            let availH = max(1, bounds.height - topReserve - bottomReserve)
            let scale = max(0.05, min(1.0, min(availW / debugLogicalSize.width, availH / debugLogicalSize.height)))
            webView.transform = CGAffineTransform(scaleX: scale, y: scale)
            webView.center = CGPoint(x: bounds.midX, y: topReserve + availH / 2)
        } else {
            // 普通可见窗口固定 1920×1080 逻辑视口（16:9），按屏幕等比缩放居中。
            // 1) iPad 可用区域约 1.44:1，直接铺满会让云游戏按该比例渲染，1920×1080 模板全部失配；
            // 2) 逻辑视口保持 1920×1080，云游戏直接协商 1080p 流，抓帧无需放大/拉伸，模板匹配最稳。
            let logical = CGSize(width: 1920, height: 1080)
            webView.transform = .identity
            webView.frame = CGRect(origin: .zero, size: logical)
            let scale = max(0.05, min(bounds.width / logical.width, bounds.height / logical.height))
            webView.transform = CGAffineTransform(scaleX: scale, y: scale)
            webView.center = CGPoint(x: bounds.midX, y: bounds.midY)
        }
    }

    func handleSceneGeometryChange() {
        guard debugViewEnabled || currentWindowMode == "visible" else { return }
        window.frame = windowScene.coordinateSpace.bounds
        rootVC.view.setNeedsLayout()
        layoutWebContent()
    }

    /// 调试视图顶部/底部 HUD 的任务与最新日志文案。
    func updateDebugStatus(task: String, running: Bool, log: String?) {
        guard debugViewEnabled else { return }
        var lines: [String] = []
        lines.append(running ? "正在执行：\(task)" : "当前状态：\(task)")
        if let log, !log.isEmpty {
            lines.append("日志：\(String(log.prefix(160)))")
        }
        rootVC.setDebugStatus(lines.joined(separator: "\n"))
    }

    private func closeAllPopups() {
        for entry in popupWindows {
            entry.window.isHidden = true
            entry.window.rootViewController = nil
        }
        popupWindows.removeAll()
    }

    // MARK: - Status

    func status() -> [String: Any] {
        return [
            "ok": true,
            "version": HOST_VERSION,
            "pid": Int(ProcessInfo.processInfo.processIdentifier),
            "port": Int(boundPort),
            "platform": "ios",
            "windowMode": currentWindowMode,
            "debugView": debugViewEnabled,
            "debugVisible": debugViewEnabled && !window.isHidden,
            "headless": currentWindowMode == "stealth",
            "isVisible": !window.isHidden,
            "isMiniaturized": false,
            "isKeyWindow": window.isKeyWindow,
            "occlusionVisible": !window.isHidden,
            "url": webView.url?.absoluteString ?? lastLoadedURL,
            "title": webView.title ?? "",
            "isLoading": webView.isLoading,
            "navCommitSeq": navCommitSeq,
            "navFinishSeq": navFinishSeq,
            "navErrorSeq": navErrorSeq,
            "lastNavError": lastNavError,
            "renderGone": renderGone,
            "webContentCrashCount": webContentCrashCount,
            "hasLoginFrame": loginFrameInfo != nil,
            "profileKey": "ios-webkit",
            "ownerPid": 0,
            "alpha": Double(window.alpha),
            "stealthStrategy": config.stealthStrategy,
            "coverVisible": !coverWindow.isHidden,
            "pipActive": pip.isActive,
            "pipFeeding": pip.isFeeding,
            "pipPossible": pip.status()["possible"] ?? false,
            "pipInfo": pip.status(),
            "videoHealth": lastVideoHealth,
            "videoStallTicks": videoStallTicks,
            "appState": UIApplication.shared.applicationState.rawValue,
            "silentAudioKeepAlive": keepAlive.silentAudioPlaying,
            "locationKeepAlive": keepAlive.locationUpdatesRunning,
            "locationAuth": keepAlive.status()["locationAuth"] ?? "unknown",
            "keepAliveInfo": keepAlive.status(),
        ]
    }

    // MARK: - Navigation

    @discardableResult
    func navigate(urlString: String) -> [String: Any] {
        LaunchTrace.trace("navigate -> \(urlString)")
        guard let url = URL(string: urlString) else {
            LaunchTrace.trace("navigate invalid url")
            return ["ok": false, "error": "invalid_url"]
        }
        let prevCommitSeq = navCommitSeq
        let prevFinishSeq = navFinishSeq
        lastLoadedURL = urlString
        renderGone = false
        loginFrameInfo = nil
        if url.isFileURL {
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            webView.load(URLRequest(url: url))
        }
        LaunchTrace.trace("navigate load issued")
        return [
            "ok": true,
            "url": urlString,
            "prevCommitSeq": prevCommitSeq,
            "prevFinishSeq": prevFinishSeq,
        ]
    }

    @discardableResult
    func reload() -> [String: Any] {
        let prevCommitSeq = navCommitSeq
        let prevFinishSeq = navFinishSeq
        renderGone = false
        loginFrameInfo = nil
        webView.reload()
        return [
            "ok": true,
            "prevCommitSeq": prevCommitSeq,
            "prevFinishSeq": prevFinishSeq,
        ]
    }

    // MARK: - Delegate callbacks

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webContentCrashCount += 1
        renderGone = true
        loginFrameInfo = nil
        LaunchTrace.trace("webViewWebContentProcessDidTerminate count=\(webContentCrashCount)")
        NSLog("[m7a-ios-host] WARNING: WebContent process terminated (count=%d)", webContentCrashCount)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        if webView === self.webView {
            navCommitSeq += 1
            renderGone = false
            loginFrameInfo = nil
            LaunchTrace.trace("webView didCommit seq=\(navCommitSeq) url=\(webView.url?.absoluteString ?? "")")
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === self.webView {
            navFinishSeq += 1
            renderGone = false
            LaunchTrace.trace("webView didFinish seq=\(navFinishSeq) title=\(webView.title ?? "") url=\(webView.url?.absoluteString ?? "")")
            if currentWindowMode == "stealth" {
                Task { @MainActor in
                    _ = await self.evalJS("window.__m7aWebKitBridge && window.__m7aWebKitBridge.setBackgroundMute(true)")
                }
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if webView === self.webView {
            navErrorSeq += 1
            lastNavError = error.localizedDescription
            LaunchTrace.trace("webView didFail seq=\(navErrorSeq): \(error.localizedDescription)")
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if webView === self.webView {
            navErrorSeq += 1
            lastNavError = error.localizedDescription
            LaunchTrace.trace("webView didFailProvisional seq=\(navErrorSeq): \(error.localizedDescription)")
        }
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let width = CGFloat(windowFeatures.width?.doubleValue ?? 520.0)
        let height = CGFloat(windowFeatures.height?.doubleValue ?? 640.0)
        let size = CGSize(width: max(320, min(width, 1280)), height: max(420, min(height, 900)))

        let popupWebView = WKWebView(frame: CGRect(origin: .zero, size: size), configuration: configuration)
        popupWebView.navigationDelegate = self
        popupWebView.uiDelegate = self
        popupWebView.customUserAgent = self.webView.customUserAgent

        let popupVC = HostRootViewController()
        popupVC.view.backgroundColor = .black
        popupVC.view.addSubview(popupWebView)

        let popupWindow = UIWindow(windowScene: windowScene)
        popupWindow.rootViewController = popupVC
        popupWindow.frame = CGRect(origin: .zero, size: size)
        popupWindow.windowLevel = UIWindow.Level(
            rawValue: window.windowLevel.rawValue + (debugViewEnabled ? 1 : 0)
        )
        if debugViewEnabled {
            popupWindow.alpha = 1.0
            popupWindow.isUserInteractionEnabled = true
            popupWindow.makeKeyAndVisible()
        } else if currentWindowMode == "stealth" {
            popupWindow.alpha = CGFloat(max(0.001, min(1.0, config.stealthAlpha)))
            popupWindow.isUserInteractionEnabled = false
            popupWindow.isHidden = false
        } else {
            popupWindow.alpha = 1.0
            popupWindow.makeKeyAndVisible()
        }

        popupWindows.append((window: popupWindow, webView: popupWebView))
        return popupWebView
    }

    func webViewDidClose(_ webView: WKWebView) {
        if let idx = popupWindows.firstIndex(where: { $0.webView === webView }) {
            let entry = popupWindows.remove(at: idx)
            entry.window.isHidden = true
            entry.window.rootViewController = nil
        }
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor () -> Void
    ) {
        NSLog("[m7a-ios-host] JS alert: %@", message)
        completionHandler()
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping @MainActor (Bool) -> Void
    ) {
        NSLog("[m7a-ios-host] JS confirm: %@", message)
        completionHandler(true)
    }

    // MARK: - WKScriptMessageHandlerWithReply（m7frame / m7loginFrame）

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) async -> (Any?, String?) {
        if message.name == "m7loginFrame" {
            self.loginFrameInfo = message.frameInfo
            return (["registered": true], nil)
        }

        guard message.name == "m7frame", let body = message.body as? [String: Any] else {
            return (nil, "invalid_message")
        }
        let reqId = (body["reqId"] as? String) ?? "unknown"
        let b64 = (body["base64"] as? String) ?? ""
        let imgData = Data(base64Encoded: b64) ?? Data()
        let frame = CapturedFrame(
            data: imgData,
            format: (body["format"] as? String) ?? "jpeg",
            width: (body["width"] as? Int) ?? 0,
            height: (body["height"] as? Int) ?? 0,
            sourceWidth: (body["sourceWidth"] as? Int) ?? 0,
            sourceHeight: (body["sourceHeight"] as? Int) ?? 0,
            rvfcFrames: (body["rvfcFrames"] as? Int) ?? 0
        )
        if let cont = self.pendingFrameContinuations.removeValue(forKey: reqId) {
            cont.resume(returning: frame)
        }
        return (["received": true, "bytes": imgData.count], nil)
    }

    // MARK: - JS Evaluation

    /// 任何 JS 求值都必须有超时：App 切后台后 WebKit 可能挂起 WebContent，没有超时会让
    /// 调用方（页面探测、任务点击、画中画抓帧）永久卡死甚至堆积成雪崩。
    private func withTimeout<T>(_ seconds: Double, fallback: T, operation: @escaping @MainActor () async -> T) async -> T {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { @MainActor in await operation() }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(0.05, seconds) * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? fallback
        }
    }

    func evalJS(_ script: String, timeout: Double = 2.5) async -> [String: Any] {
        await withTimeout(timeout, fallback: ["ok": false, "error": "js_timeout"]) { @MainActor in
            do {
                let result = try await self.webView.evaluateJavaScript(script)
                return self.decodeJSResult(result)
            } catch {
                return ["ok": false, "error": String(describing: error)]
            }
        }
    }

    func callAsyncJS(_ body: String, timeout: Double = 3.0) async -> [String: Any] {
        await withTimeout(timeout, fallback: ["ok": false, "error": "js_async_timeout"]) { @MainActor in
            do {
                let result = try await self.webView.callAsyncJavaScript(body, arguments: [:], in: nil, contentWorld: .page)
                return self.decodeJSResult(result)
            } catch {
                return ["ok": false, "error": String(describing: error)]
            }
        }
    }

    func evalLoginFrame(_ script: String) async -> [String: Any] {
        guard let frameInfo = loginFrameInfo else {
            return ["ok": false, "error": "login_frame_not_ready"]
        }
        do {
            let result: Any? = try await withCheckedThrowingContinuation { cont in
                webView.evaluateJavaScript(script, in: frameInfo, in: .page) { evalResult in
                    switch evalResult {
                    case .success(let value):
                        cont.resume(returning: value)
                    case .failure(let err):
                        cont.resume(throwing: err)
                    }
                }
            }
            return decodeJSResult(result)
        } catch {
            loginFrameInfo = nil
            return ["ok": false, "error": String(describing: error)]
        }
    }

    private func decodeJSResult(_ result: Any?) -> [String: Any] {
        if let str = result as? String,
           let data = str.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) {
            return ["ok": true, "result": parsed]
        }
        if let result {
            if JSONSerialization.isValidJSONObject(["v": result]) {
                return ["ok": true, "result": result]
            }
            return ["ok": true, "result": String(describing: result)]
        }
        return ["ok": true, "result": NSNull()]
    }

    // MARK: - Frame Capture

    func captureFrame(crop: [Double], format: String, quality: Double, method: String) async -> HTTPResponsePayload {
        let reqId = "f_\(UUID().uuidString.prefix(8))"
        let safeFormat = (format == "png") ? "png" : "jpeg"
        let safeMethod = (method == "webgl") ? "webgl" : "2d"
        let safeQuality = max(0.1, min(1.0, quality))
        let cropList = crop.count == 4 ? crop : [0.0, 0.0, 1.0, 1.0]

        let frameTask = Task<CapturedFrame, Error> { @MainActor in
            try await withCheckedThrowingContinuation { cont in
                self.pendingFrameContinuations[reqId] = cont
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    if let stale = self.pendingFrameContinuations.removeValue(forKey: reqId) {
                        stale.resume(throwing: NSError(
                            domain: "M7AWebKit",
                            code: -1,
                            userInfo: [NSLocalizedDescriptionKey: "capture_timeout"]
                        ))
                    }
                }
            }
        }

        let optsObj: [String: Any] = [
            "reqId": reqId,
            "crop": cropList,
            "format": safeFormat,
            "quality": safeQuality,
            "method": safeMethod,
        ]
        guard let optsData = try? JSONSerialization.data(withJSONObject: optsObj),
              let optsJSON = String(data: optsData, encoding: .utf8)
        else {
            _ = pendingFrameContinuations.removeValue(forKey: reqId)
            return .json(["ok": false, "error": "invalid_capture_opts"])
        }

        let jsBody = "if (!window.__m7aWebKitBridge) return JSON.stringify({ok:false,error:'bridge_missing'}); return JSON.stringify(await window.__m7aWebKitBridge.captureFrame(\(optsJSON)));"
        let jsRes = await callAsyncJS(jsBody)
        if let ok = jsRes["ok"] as? Bool, !ok {
            if let cont = pendingFrameContinuations.removeValue(forKey: reqId) {
                cont.resume(throwing: NSError(
                    domain: "M7AWebKit",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: (jsRes["error"] as? String) ?? "eval_failed"]
                ))
            }
            return .json(jsRes)
        }
        if let resDict = jsRes["result"] as? [String: Any], (resDict["ok"] as? Bool) == false {
            if let cont = pendingFrameContinuations.removeValue(forKey: reqId) {
                cont.resume(throwing: NSError(
                    domain: "M7AWebKit",
                    code: -3,
                    userInfo: [NSLocalizedDescriptionKey: (resDict["error"] as? String) ?? "capture_failed"]
                ))
            }
            return .json(resDict)
        }

        do {
            let frame = try await frameTask.value
            if frame.data.isEmpty {
                return .json(["ok": false, "error": "empty_frame_data"])
            }
            let contentType = (frame.format == "png") ? "image/png" : "image/jpeg"
            return .binary(
                data: frame.data,
                contentType: contentType,
                headers: [
                    "X-M7A-Capture-Ok": "1",
                    "X-M7A-Format": frame.format,
                    "X-M7A-Width": "\(frame.width)",
                    "X-M7A-Height": "\(frame.height)",
                    "X-M7A-Source-Width": "\(frame.sourceWidth)",
                    "X-M7A-Source-Height": "\(frame.sourceHeight)",
                    "X-M7A-RVFC-Frames": "\(frame.rvfcFrames)",
                ]
            )
        } catch {
            return .json(["ok": false, "error": error.localizedDescription])
        }
    }

    func takePageSnapshot() async -> HTTPResponsePayload {
        do {
            let image: UIImage = try await withCheckedThrowingContinuation { cont in
                webView.takeSnapshot(with: nil) { img, err in
                    if let err {
                        cont.resume(throwing: err)
                    } else if let img {
                        cont.resume(returning: img)
                    } else {
                        cont.resume(throwing: NSError(
                            domain: "M7AWebKit",
                            code: -4,
                            userInfo: [NSLocalizedDescriptionKey: "empty_snapshot"]
                        ))
                    }
                }
            }
            guard let pngData = image.pngData() else {
                return .json(["ok": false, "error": "snapshot_encode_failed"])
            }
            let pxW = Int(image.size.width * image.scale)
            let pxH = Int(image.size.height * image.scale)
            return .binary(
                data: pngData,
                contentType: "image/png",
                headers: [
                    "X-M7A-Capture-Ok": "1",
                    "X-M7A-Format": "png",
                    "X-M7A-Width": "\(pxW)",
                    "X-M7A-Height": "\(pxH)",
                ]
            )
        } catch {
            return .json(["ok": false, "error": error.localizedDescription])
        }
    }

    // MARK: - Background keep-alive（无声音频 / 粗定位）

    @discardableResult
    func startKeepAlive() -> [String: Any] {
        keepAlive.start(config: config)
        return keepAlive.status()
    }

    @discardableResult
    func stopKeepAlive() -> [String: Any] {
        keepAlive.stop()
        return keepAlive.status()
    }

    func keepAliveStatus() -> [String: Any] {
        return keepAlive.status()
    }

    // MARK: - Picture in Picture（保活 + 实时进度）

    @discardableResult
    func startPiP() -> [String: Any] {
        return pip.start()
    }

    @discardableResult
    func stopPiP() -> [String: Any] {
        return pip.stop()
    }

    func pipStatus() -> [String: Any] {
        return pip.status()
    }

    struct PiPSnapshot {
        let image: UIImage
        let rvfcFrames: Int
    }

    /// 画中画喂帧用：优先从 <video> 元素抓实时帧（后台也能取到内容），失败退回 WKWebView 快照。
    /// 整体限时，避免后台 WebKit 挂起时把喂帧循环永久卡死。
    func snapshotImageForPiP() async -> PiPSnapshot? {
        let payload = await withTimeout(1.4, fallback: HTTPResponsePayload.json(["ok": false, "error": "pip_capture_timeout"])) { @MainActor in
            await self.captureFrame(crop: [0.0, 0.0, 1.0, 1.0], format: "jpeg", quality: self.config.pipQuality, method: "2d")
        }
        if case .binary(let data, _, let headers) = payload, let image = UIImage(data: data) {
            let rvfc = Int(headers["X-M7A-RVFC-Frames"] ?? "") ?? -1
            return PiPSnapshot(image: image, rvfcFrames: rvfc)
        }
        let snap = await withTimeout(0.8, fallback: nil as UIImage?) { @MainActor in
            await self.takeSnapshotImage()
        }
        if let snap { return PiPSnapshot(image: snap, rvfcFrames: -1) }
        return nil
    }

    func takeSnapshotImage() async -> UIImage? {
        do {
            return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UIImage, Error>) in
                webView.takeSnapshot(with: nil) { img, err in
                    if let err {
                        cont.resume(throwing: err)
                    } else if let img {
                        cont.resume(returning: img)
                    } else {
                        cont.resume(throwing: NSError(
                            domain: "M7AWebKit",
                            code: -5,
                            userInfo: [NSLocalizedDescriptionKey: "empty_snapshot"]
                        ))
                    }
                }
            }
        } catch {
            return nil
        }
    }

    // MARK: - Clipboard / Cookies / Quit

    func setClipboard(_ text: String) -> [String: Any] {
        UIPasteboard.general.string = text
        return ["ok": true]
    }

    func flushCookies() async -> [String: Any] {
        let store = webView.configuration.websiteDataStore.httpCookieStore
        let count: Int = await withCheckedContinuation { cont in
            store.getAllCookies { cookies in
                cont.resume(returning: cookies.count)
            }
        }
        return ["ok": true, "cookieCount": count]
    }

    func getCookiesJSON() async -> [String: Any] {
        let store = webView.configuration.websiteDataStore.httpCookieStore
        let list: [[String: Any]] = await withCheckedContinuation { cont in
            store.getAllCookies { cookies in
                let serialized: [[String: Any]] = cookies.map { c in
                    var dict: [String: Any] = [
                        "name": c.name,
                        "value": c.value,
                        "domain": c.domain,
                        "path": c.path,
                        "secure": c.isSecure,
                        "httpOnly": c.isHTTPOnly,
                    ]
                    if let exp = c.expiresDate {
                        dict["expiry"] = Int(exp.timeIntervalSince1970)
                    }
                    return dict
                }
                cont.resume(returning: serialized)
            }
        }
        return ["ok": true, "cookies": list]
    }

    var isCurrentlyQuitting: Bool { isQuitting }

    func gracefulQuit(stopCloudGame: Bool) {
        guard !isQuitting else { return }
        isQuitting = true
        idleTimer?.invalidate()
        pip.shutdown()
        keepAlive.stop()
        closeAllPopups()

        Task { @MainActor in
            if stopCloudGame {
                _ = await self.evalJS("window.__m7aWebKitBridge && window.__m7aWebKitBridge.releaseAll()")
                _ = await self.evalJS("window.__m7aWebKitBridge && window.__m7aWebKitBridge.stopGame()")
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
            _ = await self.flushCookies()
            self.restoreBrightness()
            UIApplication.shared.isIdleTimerDisabled = false
            HostFiles.removeSessionFileIfMatching(HostConfig.sessionFileURL)
            NSLog("[m7a-ios-host] graceful quit complete (stopCloudGame=%@)", stopCloudGame ? "true" : "false")
            // iOS 不允许普通 App 自行退出，但这是自签名实验 App，按宿主的 /quit 语义直接结束进程。
            exit(0)
        }
    }
}