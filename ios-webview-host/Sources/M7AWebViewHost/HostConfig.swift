import Foundation
import Security

/// iOS 宿主的配置。首次启动会在 App 的「文件」目录（Documents）生成 m7a-host-config.json，
/// 可以直接用「文件」App 或 Xcode 的设备容器下载来修改。
struct HostConfig {
    var mode: String = "stealth"        // "stealth"（有头但看不见）| "visible"（正常窗口，用来登录/调试）
    var debugView: Bool = false         // 调试开关：打开后把隐藏的 WKWebView 提到最前（等比缩放）显示给用户看
    var port: UInt16 = 18377            // HTTP 控制端口；0 = 系统随机分配
    var token: String = ""              // X-M7A-Token，与 macOS 版一致；首次启动自动生成
    var url: String = "https://sr.mihoyo.com/cloud/"
    var ephemeral: Bool = false         // true = 不持久化网站数据（每次都要重新登录）
    var storeUUID: String = ""          // WKWebsiteDataStore(forIdentifier:) 的 UUID，保证升级/重装 App 前登录态不丢
    var fullscreen: Bool = false        // 仅 visible 模式：隐藏状态栏与 Home Indicator（本 App 一直隐藏）
    var stealthStrategy: String = "cover" // "cover" = 底层窗口正常渲染 + 顶层纯色窗口盖住（推荐）；"alpha" = macOS 同款近透明窗口
    var coverLabel: String = ""         // cover 策略时顶层遮挡窗口上显示的提示文字，空 = 纯黑
    var stealthAlpha: Double = 0.01     // 仅 stealthStrategy=alpha 时生效
    var stealthWidth: Double = 1280     // stealth 窗口的逻辑尺寸（对齐 macOS 版 NSWindow 的 1280×720）
    var stealthHeight: Double = 720
    var bindHost: String = "127.0.0.1"  // "127.0.0.1" 配合 USB 端口转发；"0.0.0.0" 走局域网（注意令牌）
    var dimBrightness: Bool = false     // stealth 模式下把屏幕亮度压到 0（会改系统亮度，退出/切回 visible 时恢复）
    var idleExitSeconds: Double = 0     // >0 时：超过这么久没有控制请求就自动 releaseAll + stopGame 并退出，0 = 关闭
    var pipKeepAlive: Bool = true       // 用画中画（AVSampleBufferDisplayLayer 内容源）显示实时进度并保活后台
    var pipAutoStart: Bool = true       // App 即将切后台时自动拉起画中画
    var pipInterval: Double = 0.2       // 画中画喂帧间隔（秒）；默认 5fps，避免 1fps 卡顿
    var pipQuality: Double = 0.6        // 画中画截图 JPEG 质量
    var silentAudioKeepAlive: Bool = true   // 循环播放静音音频保活（UIBackgroundModes: audio）
    var locationKeepAlive: Bool = true      // 粗定位持续上报保活（UIBackgroundModes: location + 位置权限）
    var locationAccuracyMeters: Double = 3000 // 粗定位精度（米）：<=10 十米级 / <=100 百米级 / <=1000 公里级 / 更大 3 公里级
    var locationIndicator: Bool = false     // true 时后台定位会显示状态栏箭头/蓝色胶囊（Always 权限下可关）
    var configVersion: Int = 2              // 配置迁移版本：旧版 pipInterval=1.0 自动升级为 0.2s

    static var documentsDir: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    static var configFileURL: URL { documentsDir.appendingPathComponent("m7a-host-config.json") }
    static var sessionFileURL: URL { documentsDir.appendingPathComponent("m7a-host-session.json") }

    static func randomTokenHex(byteCount: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        if status != errSecSuccess {
            for idx in 0..<byteCount {
                bytes[idx] = UInt8.random(in: 0...255)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func load() -> HostConfig {
        var cfg = HostConfig()
        // 文件里没有 configVersion 字段时视为 v1 旧配置，下面会触发一次迁移。
        cfg.configVersion = 0
        if let data = try? Data(contentsOf: configFileURL),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let v = obj["mode"] as? String { cfg.mode = (v == "visible") ? "visible" : "stealth" }
            if let v = obj["debugView"] as? Bool { cfg.debugView = v }
            if let v = obj["port"] as? NSNumber { cfg.port = UInt16(clamping: v.intValue) }
            if let v = obj["token"] as? String { cfg.token = v }
            if let v = obj["url"] as? String, !v.isEmpty { cfg.url = v }
            if let v = obj["ephemeral"] as? Bool { cfg.ephemeral = v }
            if let v = obj["storeUUID"] as? String { cfg.storeUUID = v }
            if let v = obj["fullscreen"] as? Bool { cfg.fullscreen = v }
            if let v = obj["stealthStrategy"] as? String { cfg.stealthStrategy = (v == "alpha") ? "alpha" : "cover" }
            if let v = obj["coverLabel"] as? String { cfg.coverLabel = v }
            if let v = obj["stealthAlpha"] as? NSNumber { cfg.stealthAlpha = v.doubleValue }
            if let v = obj["stealthWidth"] as? NSNumber { cfg.stealthWidth = v.doubleValue }
            if let v = obj["stealthHeight"] as? NSNumber { cfg.stealthHeight = v.doubleValue }
            if let v = obj["bindHost"] as? String, !v.isEmpty { cfg.bindHost = v }
            if let v = obj["dimBrightness"] as? Bool { cfg.dimBrightness = v }
            if let v = obj["idleExitSeconds"] as? NSNumber { cfg.idleExitSeconds = v.doubleValue }
            if let v = obj["pipKeepAlive"] as? Bool { cfg.pipKeepAlive = v }
            if let v = obj["pipAutoStart"] as? Bool { cfg.pipAutoStart = v }
            if let v = obj["pipInterval"] as? NSNumber { cfg.pipInterval = v.doubleValue }
            if let v = obj["pipQuality"] as? NSNumber { cfg.pipQuality = v.doubleValue }
            if let v = obj["silentAudioKeepAlive"] as? Bool { cfg.silentAudioKeepAlive = v }
            if let v = obj["locationKeepAlive"] as? Bool { cfg.locationKeepAlive = v }
            if let v = obj["locationAccuracyMeters"] as? NSNumber { cfg.locationAccuracyMeters = v.doubleValue }
            if let v = obj["locationIndicator"] as? Bool { cfg.locationIndicator = v }
            if let v = obj["configVersion"] as? NSNumber { cfg.configVersion = v.intValue }
        }

        var changed = false
        if cfg.token.count < 32 {
            cfg.token = randomTokenHex()
            changed = true
        }
        if UUID(uuidString: cfg.storeUUID) == nil {
            cfg.storeUUID = UUID().uuidString
            changed = true
        }
        if cfg.stealthAlpha < 0.001 || cfg.stealthAlpha > 1.0 { cfg.stealthAlpha = 0.01 }
        if cfg.stealthWidth < 320 { cfg.stealthWidth = 1280 }
        if cfg.stealthHeight < 240 { cfg.stealthHeight = 720 }
        if cfg.configVersion < 2 {
            // v1 默认 1.0s（约 1fps）体感太卡，升级到 0.2s（5fps）；用户自定义的非 1.0 值保留。
            if abs(cfg.pipInterval - 1.0) < 0.001 || cfg.pipInterval <= 0 { cfg.pipInterval = 0.2 }
            cfg.configVersion = 2
            changed = true
        }
        if cfg.pipInterval < 0.1 { cfg.pipInterval = 0.1 }
        if cfg.pipInterval > 2.0 { cfg.pipInterval = 2.0 }
        if cfg.pipQuality < 0.2 || cfg.pipQuality > 1.0 { cfg.pipQuality = 0.6 }
        if cfg.locationAccuracyMeters < 10 { cfg.locationAccuracyMeters = 10 }
        if changed || !FileManager.default.fileExists(atPath: configFileURL.path) {
            cfg.save()
        }
        return cfg
    }

    func save() {
        let payload: [String: Any] = [
            "mode": mode,
            "debugView": debugView,
            "port": Int(port),
            "token": token,
            "url": url,
            "ephemeral": ephemeral,
            "storeUUID": storeUUID,
            "fullscreen": fullscreen,
            "stealthStrategy": stealthStrategy,
            "coverLabel": coverLabel,
            "stealthAlpha": stealthAlpha,
            "stealthWidth": stealthWidth,
            "stealthHeight": stealthHeight,
            "bindHost": bindHost,
            "dimBrightness": dimBrightness,
            "idleExitSeconds": idleExitSeconds,
            "pipKeepAlive": pipKeepAlive,
            "pipAutoStart": pipAutoStart,
            "pipInterval": pipInterval,
            "pipQuality": pipQuality,
            "silentAudioKeepAlive": silentAudioKeepAlive,
            "locationKeepAlive": locationKeepAlive,
            "locationAccuracyMeters": locationAccuracyMeters,
            "locationIndicator": locationIndicator,
            "configVersion": configVersion,
        ]
        do {
            try FileManager.default.createDirectory(at: HostConfig.documentsDir, withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: HostConfig.configFileURL, options: .atomic)
        } catch {
            NSLog("[m7a-ios-host] WARNING: failed to write config: %@", String(describing: error))
        }
    }
}

enum HostFiles {
    static func writeJSONAtomically(_ payload: [String: Any], to url: URL) {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            NSLog("[m7a-ios-host] WARNING: failed to write session file: %@", String(describing: error))
        }
    }

    static func removeSessionFileIfMatching(_ url: URL?) {
        guard let url else { return }
        guard let data = try? Data(contentsOf: url),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let filePid = obj["pid"] as? Int,
              filePid == Int(ProcessInfo.processInfo.processIdentifier)
        else { return }
        try? FileManager.default.removeItem(at: url)
    }
}