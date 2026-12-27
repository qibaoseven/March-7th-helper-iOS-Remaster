import Foundation
import Combine
import UIKit

// MARK: - 模型

struct TaskItem: Identifiable, Equatable {
    let id: String
    var name: String
    var subtitle: String
    var group: String
    var symbol: String
}

enum TaskPhase: Equatable {
    case idle, queued, running, done, failed
}

struct LogLine: Identifiable, Equatable {
    enum Level { case info, success, warning, error, python, section }
    let id = UUID()
    let date: Date
    let level: Level
    let text: String
}

// MARK: - 全局环境

@MainActor
final class AppEnvironment: ObservableObject {
    static let shared = AppEnvironment()

    let python = PythonRuntime()
    @Published var config: HostConfig
    weak var host: IOSWebCloudHost?
    private var mainWindow: UIWindow?

    @Published var boundPort: UInt16 = 0
    @Published var serverReady = false
    @Published var logs: [LogLine] = []
    @Published var hostStatus: [String: Any] = [:]
    @Published var pageProbe: [String: Any] = [:]
    @Published var probeDate: Date?
    @Published var tasks: [TaskItem] = AppEnvironment.defaultTasks
    @Published var enabled: Set<String> = Set(["daily", "power", "reward", "activity"])
    @Published var phases: [String: TaskPhase] = [:]
    @Published var running = false
    @Published var runProgress: Double = 0
    @Published var currentTaskID: String?
    @Published var debugViewEnabled = false

    private var runTask: Task<Void, Never>?
    private var statusTimer: Timer?

    // MARK: 任务目录（与 March7thAssistant module/task_catalog.py 对齐）

    static let defaultTasks: [TaskItem] = [
        TaskItem(id: "daily", name: "每日实训", subtitle: "完成当天的每日实训。", group: "每天", symbol: "checklist"),
        TaskItem(id: "power", name: "清体力", subtitle: "按体力计划、培养目标、默认副本的顺序消耗开拓力。", group: "每天", symbol: "bolt.fill"),
        TaskItem(id: "reward", name: "领取奖励", subtitle: "检查并领取已选的日常奖励。", group: "每天", symbol: "gift.fill"),
        TaskItem(id: "activity", name: "活动", subtitle: "检查签到、双倍掉落和活动热点。", group: "每天", symbol: "sparkles"),
        TaskItem(id: "fight", name: "锄大地", subtitle: "按地图路线清理大世界敌人。", group: "每天", symbol: "map.fill"),
        TaskItem(id: "echo", name: "历战余响", subtitle: "按所选星期挑战历战余响。", group: "每周", symbol: "crown.fill"),
        TaskItem(id: "currencywars", name: "货币战争", subtitle: "参加货币战争并获取每周积分。", group: "每周", symbol: "medal.fill"),
        TaskItem(id: "universe", name: "差分宇宙", subtitle: "获取差分宇宙积分，或按配置运行模拟宇宙。", group: "每周", symbol: "globe.asia.australia.fill"),
        TaskItem(id: "challenge", name: "逐光捡金", subtitle: "分别配置混沌回忆、虚构叙事和末日幻影。", group: "每周", symbol: "trophy.fill"),
        TaskItem(id: "assets", name: "资产管理", subtitle: "处理每月兑换、光锥叠加和遗器清理。", group: "按月和其他", symbol: "shippingbox.fill"),
    ]

    struct TaskGroup: Identifiable {
        let name: String
        let tasks: [TaskItem]
        var id: String { name }
    }

    var groupedTasks: [TaskGroup] {
        ["每天", "每周", "按月和其他"].compactMap { g in
            let list = tasks.filter { $0.group == g }
            return list.isEmpty ? nil : TaskGroup(name: g, tasks: list)
        }
    }

    var enabledTasks: [String] {
        tasks.map(\.id).filter { enabled.contains($0) }
    }

    init() {
        LaunchTrace.trace("AppEnvironment.init begin")
        self.config = HostConfig.load()
        self.debugViewEnabled = self.config.debugView
        LaunchTrace.trace("AppEnvironment.init done mode=\(self.config.mode) debugView=\(self.debugViewEnabled)")
    }

    // MARK: 生命周期接线

    func attach(host: IOSWebCloudHost, port: UInt16, mainWindow: UIWindow) {
        LaunchTrace.trace("AppEnvironment.attach begin port=\(port)")
        self.host = host
        self.mainWindow = mainWindow
        self.boundPort = port
        self.serverReady = port != 0
        self.config = host.config
        self.debugViewEnabled = host.debugViewEnabled
        LaunchTrace.trace("AppEnvironment.attach config ready, scheduling python.start")
        host.onDebugViewChanged = { [weak self] enabled in
            Task { @MainActor in self?.handleDebugViewChanged(enabled) }
        }
        log("宿主控制服务已就绪 · 127.0.0.1:\(port)", .success)
        log("运行模式：\(config.mode == "stealth" ? "隐身（有头看不见）" : "可见窗口") · 策略：\(config.stealthStrategy)", .info)
        python.start { [weak self] in
            LaunchTrace.trace("python.start completion fired")
            Task { @MainActor in
                guard let self else { return }
                LaunchTrace.trace("python completion: refreshPythonBootstrap begin")
                self.refreshPythonBootstrap()
                LaunchTrace.trace("python completion: refreshPythonBootstrap scheduled")
                self.refreshStatus()
                self.probePage()
                LaunchTrace.trace("python completion handled")
            }
        }
        statusTimer?.invalidate()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshStatus() }
        }
        LaunchTrace.trace("AppEnvironment.attach done")
    }

    func bringMainWindowToFront() {
        mainWindow?.makeKeyAndVisible()
    }

    // MARK: 日志

    func log(_ text: String, _ level: LogLine.Level = .info) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        for line in trimmed.split(separator: "\n", omittingEmptySubsequences: true) {
            logs.append(LogLine(date: Date(), level: level, text: String(line)))
        }
        if logs.count > 1200 { logs.removeFirst(logs.count - 1200) }
        syncDebugOverlay()
    }

    func clearLogs() {
        logs.removeAll()
        python.call("clear_logs") { _ in }
    }

    // MARK: 宿主 HTTP

    private func hostRequest(path: String, body: [String: Any] = [:], timeout: TimeInterval = 20) async throws -> [String: Any] {
        guard boundPort != 0 else { throw NSError(domain: "m7a", code: -1, userInfo: [NSLocalizedDescriptionKey: "宿主端口未就绪"]) }
        let url = URL(string: "http://127.0.0.1:\(boundPort)\(path)")!
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(config.token, forHTTPHeaderField: "X-M7A-Token")
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [])
        let (data, _) = try await URLSession.shared.data(for: req)
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return ["raw": String(data: data, encoding: .utf8) ?? ""]
        }
        return obj
    }

    func refreshStatus() {
        guard boundPort != 0 else { return }
        Task { [weak self] in
            guard let self else { return }
            if let s = try? await self.hostRequest(path: "/status", body: [:], timeout: 6) {
                self.hostStatus = s
            }
        }
    }

    func probePage() {
        guard boundPort != 0 else { return }
        let script = """
        (function(){try{var b=window.__m7aWebKitBridge;var es=(b&&typeof b.entryState==='function')?b.entryState():null;return JSON.stringify({title:document.title||'',url:String(location.href||''),readyState:document.readyState,entry:es});}catch(e){return JSON.stringify({error:String(e)});}})()
        """
        Task { [weak self] in
            guard let self else { return }
            if let r = try? await self.hostRequest(path: "/eval", body: ["script": script], timeout: 15) {
                var parsed: [String: Any] = r
                if let inner = r["result"] as? [String: Any] {
                    // 宿主 evalJS 已把 JSON 字符串解析成对象：{ok, result:{title,url,entry}}
                    parsed = inner
                } else if let s = r["result"] as? String, let d = s.data(using: .utf8),
                   let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
                    parsed = o
                }
                if let err = r["error"] as? String {
                    parsed["error"] = err
                }
                self.pageProbe = parsed
                self.probeDate = Date()
                if let e = parsed["error"] as? String {
                    self.log("页面探测返回错误：\(e)", .warning)
                }
            } else {
                self.log("页面探测失败：无法连接宿主", .warning)
            }
        }
    }

    func reloadCloud() {
        Task { [weak self] in
            guard let self else { return }
            _ = try? await self.hostRequest(path: "/reload", body: [:])
            self.log("已请求宿主重新加载云游戏页面", .info)
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self.probePage()
        }
    }

    // MARK: Python 调用

    private func pythonCall(_ fn: String, _ args: [String: Any]) async -> PythonRuntime.CallResult {
        await withCheckedContinuation { (cont: CheckedContinuation<PythonRuntime.CallResult, Never>) in
            python.call(fn, args) { cont.resume(returning: $0) }
        }
    }

    private func refreshPythonBootstrap() {
        Task { [weak self] in
            guard let self else { return }
            LaunchTrace.trace("refreshPythonBootstrap: calling python bootstrap")
            let res = await self.pythonCall("bootstrap", [:])
            LaunchTrace.trace("refreshPythonBootstrap: bootstrap returned ok=\(res.ok) err=\(res.error ?? "")")
            self.python.applyBootstrap(res)
            if res.ok {
                self.log("Python \(self.python.version) 已就绪（内嵌 CPython，无需联网）", .success)
                if let caps = res.result as? [String: Any], let list = caps["capabilities"] as? [[String: Any]] {
                    let okNames = list.filter { ($0["ok"] as? Bool) == true }.compactMap { $0["name"] as? String }
                    let missing = list.filter { ($0["ok"] as? Bool) != true }.compactMap { $0["name"] as? String }
                    self.log("已可用模块：\(okNames.joined(separator: ", "))", .python)
                    if !missing.isEmpty {
                        self.log("待补齐模块：\(missing.joined(separator: ", "))", .warning)
                    }
                }
                let t = await self.pythonCall("list_tasks", [:])
                if t.ok, let arr = t.result as? [[String: Any]], !arr.isEmpty {
                    self.log("已加载任务目录：\(arr.count) 个任务", .python)
                }
            } else {
                self.log("Python 初始化失败：\(res.error ?? "unknown")", .error)
            }
        }
    }

    // MARK: 任务执行

    func taskName(_ id: String) -> String {
        tasks.first(where: { $0.id == id })?.name ?? id
    }

    func start(_ selected: [String]? = nil) {
        guard !running else { return }
        let list = selected ?? enabledTasks
        guard !list.isEmpty else {
            log("没有选中任何任务", .warning)
            return
        }
        guard boundPort != 0 else {
            log("宿主端口未就绪，无法启动", .error)
            return
        }
        guard python.isReady else {
            log("Python 运行时尚未就绪（state=\(python.state)，正在等待初始化完成…）", .warning)
            python.start { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    if self.python.isReady {
                        self.start(selected)
                    } else {
                        self.log("Python 初始化失败：\(self.python.lastError.isEmpty ? "未知错误" : self.python.lastError)", .error)
                    }
                }
            }
            return
        }
        running = true
        runProgress = 0
        for t in list { phases[t] = .queued }
        currentTaskID = list.count == 1 ? list[0] : nil
        syncDebugOverlay()
        log("开始运行 \(list.count) 个任务：\(list.map { taskName($0) }.joined(separator: "、"))", .section)
        let token = config.token
        let port = Int(boundPort)
        runTask = Task { [weak self] in
            guard let self else { return }
            let resp = await self.pythonCall("run_tasks", ["port": port, "token": token, "tasks": list])
            let isAsync = (resp.result as? [String: Any])?["async"] as? Bool ?? false
            if resp.ok && isAsync {
                var lastSeq = 0
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 800_000_000)
                    if Task.isCancelled { break }
                    let stResp = await self.pythonCall("run_status", ["since": lastSeq])
                    guard stResp.ok, let st = stResp.result as? [String: Any] else { continue }
                    if let logs = st["logs"] as? [[String: Any]] {
                        for item in logs {
                            let seq = item["seq"] as? Int ?? 0
                            if seq > lastSeq { lastSeq = seq }
                            let msg = item["msg"] as? String ?? ""
                            let lvlStr = item["level"] as? String ?? "info"
                            let lvl: LogLine.Level = lvlStr == "error" ? .error : (lvlStr == "warning" ? .warning : (lvlStr == "success" ? .success : .python))
                            self.log(msg, lvl)
                        }
                    }
                    if let cur = st["current_task"] as? String, !cur.isEmpty {
                        self.currentTaskID = cur
                        for t in list where self.phases[t] == .queued { self.phases[t] = .running }
                        self.syncDebugOverlay()
                    }
                    if let done = st["done_count"] as? Int {
                        self.runProgress = min(1.0, Double(done) / Double(max(1, list.count)))
                    }
                    let isRunning = st["running"] as? Bool ?? false
                    if !isRunning {
                        let results = st["results"] as? [[String: Any]] ?? []
                        var map: [String: Bool] = [:]
                        for r in results {
                            if let tid = r["task_id"] as? String { map[tid] = (r["ok"] as? Bool) ?? false }
                        }
                        let overall = st["ok"] as? Bool ?? false
                        var okCount = 0
                        for t in list {
                            let ok = map[t] ?? overall
                            self.phases[t] = ok ? .done : .failed
                            if ok { okCount += 1 }
                        }
                        self.runProgress = 1.0
                        if !overall, let err = st["error"] as? String, !err.isEmpty {
                            self.log("失败：\(err)", .error)
                        }
                        self.log("本次运行结束：\(okCount)/\(list.count) 成功", overall ? .section : .error)
                        break
                    }
                }
                if Task.isCancelled {
                    self.log("已停止运行", .warning)
                }
            } else {
                // 同步回退路径（兼容旧版 Python 桥）
                for chunk in [resp.stdout ?? "", resp.stderr ?? ""] where !chunk.isEmpty {
                    self.log(chunk, resp.ok ? .python : .warning)
                }
                if resp.ok {
                    for t in list { self.phases[t] = .done }
                    self.runProgress = 1.0
                    self.log("✔ 任务完成", .success)
                } else {
                    for t in list { self.phases[t] = .failed }
                    self.log("✘ 任务失败：\(resp.error?.split(separator: "\n").last.map(String.init) ?? "未知错误")", .error)
                }
            }
            self.currentTaskID = nil
            self.running = false
            self.syncDebugOverlay()
        }
    }

    func stop() {
        guard running else { return }
        log("正在请求停止…（等待当前动作安全中断）", .warning)
        python.call("stop_tasks", [:]) { [weak self] r in
            Task { @MainActor in
                guard let self else { return }
                if !r.ok {
                    let msg = (r.result as? [String: Any])?["error"] as? String ?? r.error ?? "未知错误"
                    self.log("停止指令发送失败：\(msg)", .error)
                }
            }
        }
    }

    // MARK: 保活与宿主控制

    func setPiP(_ on: Bool) {
        Task { [weak self] in
            guard let self else { return }
            let r = try? await self.hostRequest(path: "/pip", body: ["action": on ? "start" : "stop"])
            self.log("画中画保活：\(on ? "启动" : "停止") \(r == nil ? "失败" : "已下发")", r == nil ? .warning : .info)
            self.refreshStatus()
        }
    }

    func setKeepAlive(_ on: Bool) {
        Task { [weak self] in
            guard let self else { return }
            let r = try? await self.hostRequest(path: "/keepalive", body: ["action": on ? "start" : "stop"])
            self.log("音频/定位保活：\(on ? "启动" : "停止") \(r == nil ? "失败" : "已下发")", r == nil ? .warning : .info)
            self.refreshStatus()
        }
    }

    func saveConfig() {
        config.debugView = debugViewEnabled
        config.save()
        log("配置已保存至 Documents/m7a-host-config.json（部分项重启后生效）", .success)
    }

    func resetConfig() {
        config = HostConfig.load()
        if debugViewEnabled != config.debugView {
            debugViewEnabled = config.debugView
            host?.setDebugViewEnabled(debugViewEnabled, notify: false)
            if !debugViewEnabled { bringMainWindowToFront() }
        }
        log("已重新读取配置文件", .info)
    }

    // MARK: 调试视图（显示被隐藏的云游戏网页）

    func setDebugView(_ on: Bool) {
        guard debugViewEnabled != on else { return }
        debugViewEnabled = on
        config.debugView = on
        config.save()
        host?.setDebugViewEnabled(on, notify: false)
        if on {
            log("调试视图已开启：隐藏的云游戏网页已提到最前（右上角可退出）", .info)
        } else {
            bringMainWindowToFront()
            log("调试视图已关闭：云游戏网页已恢复隐身", .info)
        }
        refreshStatus()
    }

    private func handleDebugViewChanged(_ on: Bool) {
        guard debugViewEnabled != on else {
            if !on { bringMainWindowToFront() }
            return
        }
        debugViewEnabled = on
        config.debugView = on
        config.save()
        if !on { bringMainWindowToFront() }
        log(on ? "调试视图已开启：隐藏的云游戏网页已提到最前（右上角可退出）" : "已退出调试视图：云游戏网页已恢复隐身", .info)
        refreshStatus()
    }

    private func syncDebugOverlay() {
        let taskText = running ? (currentTaskID.map { taskName($0) } ?? "准备中…") : "空闲"
        host?.updateDebugStatus(task: taskText, running: running, log: logs.last?.text)
    }

    // MARK: 状态解读辅助

    var stealthActive: Bool { (hostStatus["coverVisible"] as? Bool) ?? false }
    var pipActive: Bool { (hostStatus["pipActive"] as? Bool) ?? (hostStatus["pipFeeding"] as? Bool) ?? false }
    var silentAudioOn: Bool { (hostStatus["silentAudioKeepAlive"] as? Bool) ?? false }
    var locationOn: Bool { (hostStatus["locationKeepAlive"] as? Bool) ?? false }
    var pageTitle: String { (pageProbe["title"] as? String) ?? "" }
    var pageURL: String { (pageProbe["url"] as? String) ?? "" }

    var pageStateText: String {
        if pageURL.isEmpty { return "未探测" }
        if pageURL.contains("sr.mihoyo.com") || !pageTitle.isEmpty { return pageTitle.isEmpty ? "已加载" : pageTitle }
        return "已加载"
    }
}
