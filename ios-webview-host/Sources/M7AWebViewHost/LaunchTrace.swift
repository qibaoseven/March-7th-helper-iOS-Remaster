import Foundation
import UIKit
import Darwin

// 启动/崩溃全链路落盘日志：Documents/m7a-launch.log（Python/C 桥也写同一文件）。
// 另外把 stderr 重定向到 Documents/m7a-stderr.log，用于捕获 CPython/Py_FatalError 等输出。
// 用户可通过「文件」App → 三月七小助手 → Documents 查看。

private var gLaunchTraceFD: Int32 = -1

final class LaunchTrace {
    static let shared = LaunchTrace()

    let logURL: URL
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var installed = false

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        logURL = docs.appendingPathComponent("m7a-launch.log")
    }

    static var logPath: String { shared.logURL.path }

    static func install() {
        let t = shared
        t.lock.lock()
        if !t.installed {
            t.installed = true
            if t.fd < 0 {
                t.fd = open(t.logURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
            }
            gLaunchTraceFD = t.fd
            t.lock.unlock()

            t.logURL.path.withCString { p in
                _ = "M7A_TRACE_FILE".withCString { k in setenv(k, p, 1) }
            }
            // 把 stderr 接到同一个 Documents 目录，Python/C 层 fatal error 也能看到
            let errURL = t.logURL.deletingLastPathComponent().appendingPathComponent("m7a-stderr.log")
            errURL.path.withCString { p in
                _ = "a".withCString { m in freopen(p, m, stderr) }
            }

            // 原生崩溃信号写入启动日志（最后一条 trace 就是崩溃位置）
            for sig in [SIGSEGV, SIGABRT, SIGBUS, SIGILL, SIGTRAP, SIGFPE] {
                signal(sig) { s in
                    if gLaunchTraceFD >= 0 {
                        "[m7a-launch] FATAL SIGNAL\n".withCString { ptr in
                            _ = Darwin.write(gLaunchTraceFD, ptr, strlen(ptr))
                        }
                    }
                    _ = signal(s, SIG_DFL)
                    _ = raise(s)
                }
            }
            NSSetUncaughtExceptionHandler { exc in
                LaunchTrace.trace("UNCAUGHT OBJC EXCEPTION \(exc.name.rawValue): \(exc.reason ?? "")")
                // 给 log 落盘一点时间
                Thread.sleep(forTimeInterval: 0.15)
            }
            trace("=== LaunchTrace installed pid=\(ProcessInfo.processInfo.processIdentifier) ios=\(UIDevice.current.systemName) \(UIDevice.current.systemVersion) ===")
        } else {
            t.lock.unlock()
        }
    }

    static func trace(_ message: String) {
        let t = shared
        let line = "\(timestamp()) [\(Thread.isMainThread ? "main" : "bg")] \(message)\n"
        NSLog("[m7a-launch] %@", message)
        guard let data = line.data(using: .utf8) else { return }
        t.lock.lock()
        defer { t.lock.unlock() }
        if t.fd < 0 {
            t.fd = open(t.logURL.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        }
        guard t.fd >= 0 else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = Darwin.write(t.fd, base, data.count)
        }
    }

    private static func timestamp() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss.SSS"
        return f.string(from: Date())
    }
}
