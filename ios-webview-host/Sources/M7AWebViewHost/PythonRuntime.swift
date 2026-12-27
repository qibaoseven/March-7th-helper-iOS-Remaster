import Foundation
import Combine
#if SWIFT_PACKAGE
import PyBridge
#endif

/// 嵌入 CPython 3.15 的 Swift 封装：负责启动解释器、加载 `m7a-src/m7a_ios.py` 并以 JSON 形式调用其函数。
final class PythonRuntime: ObservableObject {
    enum State: Equatable { case idle, starting, ready, failed }

    struct Capability: Identifiable, Equatable {
        let name: String
        let ok: Bool
        let error: String
        var id: String { name }
    }

    struct CallResult {
        let ok: Bool
        let result: Any?
        let error: String?
        let stdout: String
        let stderr: String
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var version: String = "—"
    @Published private(set) var pyVersionLine: String = ""
    @Published private(set) var capabilities: [Capability] = []
    @Published private(set) var taskCount: Int = 0
    @Published private(set) var lastError: String = ""
    @Published private(set) var hasBootstrap: Bool = false

    private let queue = DispatchQueue(label: "top.m7a.ios.python", qos: .userInitiated)
    private var startCompletions: [() -> Void] = []

    // 一旦 bootstrap 成功过，解释器就已经可用；即使 state 因场景重连/状态抖动被重置也不阻塞任务启动。
    var isReady: Bool { state == .ready || hasBootstrap }

    /// 在后台初始化解释器；完成后在主线程回到 `completion`。
    func start(completion: (() -> Void)? = nil) {
        if hasBootstrap {
            if state != .ready { state = .ready }
            completion?()
            return
        }
        if let completion { startCompletions.append(completion) }
        if state == .ready { finishStart(); return }
        if state == .starting { return }
        state = .starting
        lastError = ""
        LaunchTrace.trace("PythonRuntime.start scheduled")
        queue.async {
            LaunchTrace.trace("PythonRuntime.start queue begin")
            let root = Bundle.main.resourceURL ?? Bundle.main.bundleURL
            let runtime = root.appendingPathComponent("python-runtime").path
            let src = root.appendingPathComponent("m7a-src").path
            let pyLib = runtime + "/lib/python3.15"
            let searchPaths = [pyLib, pyLib + "/lib-dynload", pyLib + "/site-packages", src].joined(separator: ":")
            let bootstrapFile = src + "/m7a_ios.py"
            LaunchTrace.trace("PythonRuntime: m7a_py_init begin runtime=\(runtime) src=\(src)")
            let rc = m7a_py_init(runtime, searchPaths, bootstrapFile)
            LaunchTrace.trace("PythonRuntime: m7a_py_init returned rc=\(rc)")
            if rc != 0 {
                let msg = String(cString: m7a_py_last_error())
                LaunchTrace.trace("PythonRuntime: init FAILED: \(msg)")
                DispatchQueue.main.async {
                    self.state = .failed
                    self.lastError = msg
                    self.version = "初始化失败"
                    self.finishStart()
                }
                return
            }
            LaunchTrace.trace("PythonRuntime: init OK; calling bootstrap")
            let boot = PythonRuntime.callOnCurrentThread("bootstrap", "{}")
            LaunchTrace.trace("PythonRuntime: bootstrap returned ok=\(boot.ok) err=\(boot.error ?? "")")
            DispatchQueue.main.async {
                self.state = .ready
                self.consumeBootstrap(boot)
                self.finishStart()
            }
        }
    }

    private func finishStart() {
        let callbacks = startCompletions
        startCompletions.removeAll()
        for cb in callbacks { cb() }
    }

    /// 异步调用 `m7a_ios.<func>`，回调在主线程。
    func call(_ funcName: String, _ args: [String: Any] = [:], completion: @escaping (CallResult) -> Void) {
        var payload: [String: Any] = ["func": funcName, "args": args]
        // 常见错误：参数不是 JSON 可序列化对象时退回空参数
        let data = (try? JSONSerialization.data(withJSONObject: payload, options: [])) ?? Data("{\"func\":\"\(funcName)\",\"args\":{}}".utf8)
        if (try? JSONSerialization.jsonObject(with: data)) == nil {
            payload = ["func": funcName, "args": [String: Any]()]
            // 重新序列化
            let fallback = (try? JSONSerialization.data(withJSONObject: payload, options: [])) ?? Data("{}".utf8)
            let json = String(data: fallback, encoding: .utf8) ?? "{}"
            dispatchCall(json, funcName: funcName, completion: completion)
            return
        }
        dispatchCall(String(data: data, encoding: .utf8) ?? "{}", funcName: funcName, completion: completion)
    }

    private func dispatchCall(_ json: String, funcName: String, completion: @escaping (CallResult) -> Void) {
        queue.async {
            let res = PythonRuntime.callOnCurrentThreadRaw(json)
            DispatchQueue.main.async { completion(res) }
        }
    }

    private static func callOnCurrentThread(_ funcName: String, _ argsJSON: String) -> CallResult {
        let payload: String
        if let obj = try? JSONSerialization.jsonObject(with: Data(argsJSON.utf8)),
           let data = try? JSONSerialization.data(withJSONObject: ["func": funcName, "args": obj], options: []) {
            payload = String(data: data, encoding: .utf8) ?? "{}"
        } else {
            payload = "{\"func\":\"\(funcName)\",\"args\":{}}"
        }
        return callOnCurrentThreadRaw(payload)
    }

    private static func callOnCurrentThreadRaw(_ payload: String) -> CallResult {
        LaunchTrace.trace("PythonRuntime.call raw begin len=\(payload.count) prefix=\(String(payload.prefix(80)))")
        guard let cstr = m7a_py_call(payload) else {
            LaunchTrace.trace("PythonRuntime.call raw returned NULL: \(String(cString: m7a_py_last_error()))")
            return CallResult(ok: false, result: nil, error: String(cString: m7a_py_last_error()), stdout: "", stderr: "")
        }
        defer { m7a_py_free(cstr) }
        let text = String(cString: cstr)
        guard let data = text.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return CallResult(ok: false, result: nil, error: "无法解析 Python 返回值：\(text.prefix(300))", stdout: "", stderr: "")
        }
        return CallResult(
            ok: (obj["ok"] as? Bool) ?? false,
            result: obj["result"],
            error: obj["error"] as? String,
            stdout: obj["stdout"] as? String ?? "",
            stderr: obj["stderr"] as? String ?? ""
        )
    }

    private func consumeBootstrap(_ r: CallResult) {
        // bootstrap 走的是原始调用（无包封），直接解析
    }

    /// 解析 bootstrap 结果（由 AppEnvironment 调用）。
    func applyBootstrap(_ r: CallResult) {
        guard r.ok, let dict = r.result as? [String: Any] else {
            lastError = r.error ?? "bootstrap 失败"
            return
        }
        hasBootstrap = true
        if state != .ready { state = .ready }
        version = dict["python"] as? String ?? "—"
        pyVersionLine = dict["version"] as? String ?? ""
        taskCount = dict["task_count"] as? Int ?? 0
        if let caps = dict["capabilities"] as? [[String: Any]] {
            capabilities = caps.map {
                Capability(name: $0["name"] as? String ?? "?", ok: $0["ok"] as? Bool ?? false, error: $0["error"] as? String ?? "")
            }
        }
    }
}
