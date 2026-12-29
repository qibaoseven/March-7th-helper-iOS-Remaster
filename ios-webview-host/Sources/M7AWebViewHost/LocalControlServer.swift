import Foundation
import Darwin
import UIKit

// 从 tools/macos/webview_host/main.swift 的 LocalControlServer 移植：
// 同一套 127.0.0.1 回环 HTTP 接口 + X-M7A-Token 校验，路由与请求/响应格式保持完全一致。

private func constantTimeEquals(_ a: String, _ b: String) -> Bool {
    let ab = Array(a.utf8)
    let bb = Array(b.utf8)
    guard ab.count == bb.count else { return false }
    var diff: UInt8 = 0
    for i in 0..<ab.count {
        diff |= ab[i] ^ bb[i]
    }
    return diff == 0
}

private func makeJSONBody(_ obj: [String: Any]) -> Data {
    (try? JSONSerialization.data(withJSONObject: obj, options: [])) ?? Data("{\"ok\":false}".utf8)
}

final class LocalControlServer: @unchecked Sendable {
    private let listenFD: Int32
    let port: UInt16
    private let authToken: String
    private let bindHost: String
    private let host: IOSWebCloudHost
    private let queue = DispatchQueue(label: "top.m7a.ios.host.http", qos: .userInitiated, attributes: .concurrent)

    init(port: UInt16, authToken: String, bindHost: String, host: IOSWebCloudHost) throws {
        LaunchTrace.trace("LocalControlServer.init begin port=\(port) bind=\(bindHost)")
        self.authToken = authToken
        self.bindHost = bindHost
        self.host = host

        Darwin.signal(SIGPIPE, SIG_IGN)

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "POSIX", code: Int(errno)) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr(bindHost)

        let bindRC = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0 else {
            let code = Int(errno)
            Darwin.close(fd)
            throw NSError(domain: "POSIX", code: code)
        }
        guard Darwin.listen(fd, 32) == 0 else {
            let code = Int(errno)
            Darwin.close(fd)
            throw NSError(domain: "POSIX", code: code)
        }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)
        LaunchTrace.trace("LocalControlServer.init complete boundPort=\(self.port) fd=\(fd)")
    }

    func start() {
        LaunchTrace.trace("LocalControlServer.start queue schedule")
        queue.async { [weak self] in
            LaunchTrace.trace("LocalControlServer accept loop started")
            guard let self else { return }
            while true {
                var clientAddr = sockaddr_in()
                var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.accept(self.listenFD, $0, &addrLen)
                    }
                }
                if clientFD < 0 { break }
                var noSigPipe: Int32 = 1
                setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                self.queue.async {
                    self.handleClient(clientFD)
                }
            }
        }
    }

    private func sendResponse(fd: Int32, status: Int, statusText: String, contentType: String, extraHeaders: [String: String], body: Data) {
        var header = "HTTP/1.1 \(status) \(statusText)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Connection: close\r\n"
        for (k, v) in extraHeaders {
            header += "\(k): \(v)\r\n"
        }
        header += "\r\n"
        var respData = Data(header.utf8)
        respData.append(body)
        respData.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            var sent = 0
            while sent < respData.count {
                let w = Darwin.write(fd, base.advanced(by: sent), respData.count - sent)
                if w <= 0 { break }
                sent += w
            }
        }
    }

    private func handleClient(_ fd: Int32) {
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var buf = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        var contentLength = 0
        var headerEnd: Int? = nil
        var headers: [String: String] = [:]

        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buf.append(contentsOf: chunk[0..<n])
            if headerEnd == nil, let range = buf.range(of: Data("\r\n\r\n".utf8)) {
                headerEnd = range.upperBound
                let headerStr = String(data: buf[..<range.lowerBound], encoding: .utf8) ?? ""
                let lines = headerStr.split(separator: "\r\n")
                for line in lines.dropFirst() {
                    if let colon = line.firstIndex(of: ":") {
                        let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        headers[key] = val
                    }
                }
                contentLength = Int(headers["content-length"] ?? "0") ?? 0
                if contentLength < 0 || contentLength > MAX_HTTP_BODY_BYTES {
                    sendResponse(
                        fd: fd, status: 413, statusText: "Payload Too Large", contentType: "application/json",
                        extraHeaders: [:], body: makeJSONBody(["ok": false, "error": "payload_too_large"])
                    )
                    return
                }
            }
            if let end = headerEnd, buf.count >= end + contentLength {
                break
            }
            if buf.count > MAX_HTTP_BODY_BYTES + 65536 {
                return
            }
        }

        guard let end = headerEnd else { return }

        let providedToken = headers["x-m7a-token"] ?? ""
        if !constantTimeEquals(providedToken, authToken) {
            sendResponse(
                fd: fd, status: 403, statusText: "Forbidden", contentType: "application/json",
                extraHeaders: [:], body: makeJSONBody(["ok": false, "error": "unauthorized"])
            )
            return
        }

        let headerStr = String(data: buf[..<end], encoding: .utf8) ?? ""
        let firstLine = headerStr.split(separator: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        let rawPath = parts.count >= 2 ? String(parts[1]) : "/"
        let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath

        let bodyEnd = min(buf.count, end + contentLength)
        let bodyData = buf.count > end ? Data(buf[end..<bodyEnd]) : Data()
        let jsonBody = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any] ?? [:]

        let sem = DispatchSemaphore(value: 0)
        var payload: HTTPResponsePayload = .json(["ok": false, "error": "unhandled"])

        Task { @MainActor in
            self.host.recordActivity()
            payload = await self.dispatch(path: path, body: jsonBody)
            sem.signal()
        }
        sem.wait()

        switch payload {
        case .binary(let data, let contentType, let extraHeaders):
            sendResponse(fd: fd, status: 200, statusText: "OK", contentType: contentType, extraHeaders: extraHeaders, body: data)
        case .error(let status, let statusText, let message):
            sendResponse(
                fd: fd, status: status, statusText: statusText, contentType: "application/json",
                extraHeaders: [:], body: makeJSONBody(["ok": false, "error": message])
            )
        }
    }

    @MainActor
    private func dispatch(path: String, body: [String: Any]) async -> HTTPResponsePayload {
        switch path {
        case "/status":
            return .json(host.status())

        case "/heartbeat", "/adopt":
            // iOS 版没有独立的宿主子进程，ownerPid 只做兼容性接收，不参与保活。
            return .json(["ok": true, "pid": Int(ProcessInfo.processInfo.processIdentifier)])

        case "/navigate":
            let url = (body["url"] as? String) ?? DEFAULT_CLOUD_URL
            return .json(host.navigate(urlString: url))

        case "/reload":
            return .json(host.reload())

        case "/window_mode":
            let mode = (body["mode"] as? String) ?? "visible"
            let fullscreen = body["fullscreen"] as? Bool
            return .json(host.setWindowMode(mode, fullscreen: fullscreen))

        case "/debug_view":
            let enabled: Bool
            if let v = body["enabled"] as? Bool {
                enabled = v
            } else {
                enabled = ((body["action"] as? String) ?? "open") != "close"
            }
            return .json(host.setDebugViewEnabled(enabled))

        case "/probe":
            let res = await host.evalJS(
                "JSON.stringify({ probe: window.__m7aWebKitBridge ? window.__m7aWebKitBridge.probe() : null, entry: window.__m7aWebKitBridge ? window.__m7aWebKitBridge.entryState() : null })"
            )
            return .json(res)

        case "/capture":
            let cropNums = (body["crop"] as? [NSNumber])?.map { $0.doubleValue } ?? [0.0, 0.0, 1.0, 1.0]
            let format = (body["format"] as? String) ?? "jpeg"
            let quality = (body["quality"] as? NSNumber)?.doubleValue ?? 0.92
            let method = (body["method"] as? String) ?? "2d"
            return await host.captureFrame(crop: cropNums, format: format, quality: quality, method: method)

        case "/snapshot":
            return await host.takePageSnapshot()

        case "/eval":
            let script = (body["script"] as? String) ?? "null"
            if (body["async"] as? Bool) == true {
                return .json(await host.callAsyncJS(script))
            }
            return .json(await host.evalJS(script))

        case "/eval_login_frame":
            let script = (body["script"] as? String) ?? "null"
            return .json(await host.evalLoginFrame(script))

        case "/keepalive":
            let action = (body["action"] as? String) ?? "status"
            switch action {
            case "start":
                return .json(host.startKeepAlive())
            case "stop":
                return .json(host.stopKeepAlive())
            default:
                return .json(host.keepAliveStatus())
            }

        case "/pip":
            let action = (body["action"] as? String) ?? "status"
            switch action {
            case "start":
                return .json(host.startPiP())
            case "stop":
                return .json(host.stopPiP())
            default:
                return .json(host.pipStatus())
            }

        case "/clipboard":
            let text = (body["text"] as? String) ?? ""
            return .json(host.setClipboard(text))

        case "/cookies":
            return .json(await host.getCookiesJSON())

        case "/flush_cookies":
            return .json(await host.flushCookies())

        case "/cv/status":
            return .json([
                "ok": true,
                "available": OpenCVNative.isAvailable,
                "version": OpenCVNative.version,
            ])

        case "/cv/match_template":
            let frameKey = (body["frame_hash"] as? String) ?? ""
            let tplB64 = (body["template_base64"] as? String) ?? ""
            let method = (body["method"] as? NSNumber)?.intValue ?? 5
            guard !frameKey.isEmpty, let tplData = Data(base64Encoded: tplB64), !tplData.isEmpty else {
                return .json(["ok": false, "error": "missing_frame_key_or_template"])
            }
            do {
                if let fb = body["frame_base64"] as? String, !fb.isEmpty, let frameData = Data(base64Encoded: fb) {
                    try OpenCVNative.cacheFrame(key: frameKey, jpegData: frameData)
                }
                let r = try OpenCVNative.matchCached(frameKey: frameKey, templateData: tplData, method: method)
                let headers: [String: String] = [
                    "X-M7A-CV-Ok": "1",
                    "X-M7A-CV-Shape": "\(r.width),\(r.height)",
                    "X-M7A-CV-Min": String(format: "%.8g", r.minVal),
                    "X-M7A-CV-Max": String(format: "%.8g", r.maxVal),
                    "X-M7A-CV-MinLoc": "\(r.minLoc.0),\(r.minLoc.1)",
                    "X-M7A-CV-MaxLoc": "\(r.maxLoc.0),\(r.maxLoc.1)",
                    "X-M7A-CV-Ms": String(format: "%.3f", r.elapsedMs),
                    "X-M7A-CV-Backend": "opencv-\(OpenCVNative.version)",
                ]
                return .binary(data: r.data, contentType: "application/octet-stream", headers: headers)
            } catch {
                return .json(["ok": false, "error": error.localizedDescription])
            }

        case "/diag/match":
            return .json(MatchDiagnostics.shared.report(body))

        case "/diag/status":
            return .json(MatchDiagnostics.shared.status())

        case "/ai/status":
            return .json(await ScreenAIService.shared.status())

        case "/ai/classify":
            let b64 = (body["image_base64"] as? String) ?? ""
            guard let data = Data(base64Encoded: b64), !data.isEmpty else {
                return .json(["ok": false, "error": "missing_image_base64"])
            }
            return .json(await ScreenAIService.shared.classify(jpegData: data))

        case "/ocr":
            let b64 = (body["image_base64"] as? String) ?? ""
            let langs = (body["languages"] as? [String]) ?? ["zh-Hans", "en-US"]
            return .json(await VisionOCR.recognize(base64PNG: b64, languages: langs))

        case "/quit":
            let stopCloudGame = (body["stopGame"] as? Bool) ?? false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                Task { @MainActor in
                    self.host.gracefulQuit(stopCloudGame: stopCloudGame)
                }
            }
            return .json(["ok": true, "quitting": true])

        default:
            return .error(status: 404, statusText: "Not Found", message: "unknown_path: \(path)")
        }
    }
}