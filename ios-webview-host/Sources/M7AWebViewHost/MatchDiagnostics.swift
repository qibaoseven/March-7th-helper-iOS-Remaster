import Foundation
import UIKit

/// Records recent screen-match attempts, writes a rolling match log, and saves
/// the frame that produced the best score so the user can inspect it in Files.
final class MatchDiagnostics {
    static let shared = MatchDiagnostics()

    private let lock = NSLock()
    private var entries: [(time: Date, matched: Bool, screenId: String, score: Double, backend: String, screenshot: String)] = []
    private let windowSeconds: TimeInterval = 60
    private let docs: URL
    private let debugDir: URL
    private let matchLogURL: URL
    private var lastNamedSave: Date = .distantPast

    private init() {
        docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        debugDir = docs.appendingPathComponent("m7a-debug", isDirectory: true)
        matchLogURL = docs.appendingPathComponent("m7a-match.log")
        try? FileManager.default.createDirectory(at: debugDir, withIntermediateDirectories: true)
    }

    private func appendLog(_ line: String) {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let text = "\(formatter.string(from: Date())) \(line)\n"
        LaunchTrace.trace(line)
        if !FileManager.default.fileExists(atPath: matchLogURL.path) {
            FileManager.default.createFile(atPath: matchLogURL.path, contents: nil)
        }
        if let handle = try? FileHandle(forWritingTo: matchLogURL) {
            defer { try? handle.close() }
            try? handle.seekToEnd()
            if let data = text.data(using: .utf8) { try? handle.write(contentsOf: data) }
        }
    }

    private func pruneLocked(now: Date) {
        let cutoff = now.addingTimeInterval(-windowSeconds)
        entries.removeAll { $0.time < cutoff }
        if entries.count > 400 { entries.removeFirst(entries.count - 400) }
    }

    private func summaryLocked(now: Date) -> (matchedCount: Int, highest: (screenId: String, score: Double, backend: String, shot: String)?) {
        pruneLocked(now: now)
        let matchedCount = entries.filter { $0.matched }.count
        var highest: (screenId: String, score: Double, backend: String, shot: String)? = nil
        if let e = entries.max(by: { a, b in
            if a.score != b.score { return a.score < b.score }
            return a.time < b.time
        }) {
            highest = (screenId: e.screenId, score: e.score, backend: e.backend, shot: e.screenshot)
        }
        return (matchedCount, highest)
    }

    func report(_ body: [String: Any]) -> [String: Any] {
        let now = Date()
        let matched = (body["matched"] as? Bool) ?? ((body["matched"] as? NSNumber)?.boolValue ?? false)
        let score = (body["score"] as? Double) ?? ((body["score"] as? NSNumber)?.doubleValue ?? 0)
        let screenId = (body["screen_id"] as? String) ?? "unknown"
        let backend = (body["backend"] as? String) ?? "unknown"
        let threshold = (body["threshold"] as? Double) ?? ((body["threshold"] as? NSNumber)?.doubleValue ?? 0)
        let topText = (body["top"] as? String) ?? ""
        let note = (body["note"] as? String) ?? ""

        lock.lock()
        defer { lock.unlock() }
        pruneLocked(now: now)

        var savedPath = ""
        if let b64 = body["frame_base64"] as? String, !b64.isEmpty, let data = Data(base64Encoded: b64), !data.isEmpty {
            let latest = debugDir.appendingPathComponent("latest_match.jpg")
            try? data.write(to: latest, options: .atomic)
            savedPath = latest.path
            // Keep a timestamped history, throttled so a tight loop does not flood the folder.
            if matched || now.timeIntervalSince(lastNamedSave) >= 1.5 {
                lastNamedSave = now
                let fmt = DateFormatter()
                fmt.locale = Locale(identifier: "en_US_POSIX")
                fmt.dateFormat = "yyyyMMdd-HHmmss-SSS"
                let safeId = screenId.replacingOccurrences(of: "/", with: "_")
                let name = "\(fmt.string(from: now))_\(safeId)_\(String(format: "%.3f", score)).jpg"
                let shot = debugDir.appendingPathComponent("matches", isDirectory: true)
                try? FileManager.default.createDirectory(at: shot, withIntermediateDirectories: true)
                let url = shot.appendingPathComponent(name)
                if (try? data.write(to: url, options: .atomic)) != nil {
                    savedPath = url.path
                }
            }
        }
        entries.append((now, matched, screenId, score, backend, savedPath))
        let sum = summaryLocked(now: now)
        let high = sum.highest
        let recentMatched = sum.matchedCount > 0
        var line = "[match] 最近\(Int(windowSeconds))s: 匹配到=\(recentMatched ? "是" : "否") 命中次数=\(sum.matchedCount)"
        if let high {
            line += String(format: " 最高=%@ %.4f (backend=%@)", high.screenId, high.score, high.backend)
        }
        line += String(format: " | 本次: matched=%@ best=%@ score=%.4f threshold=%.2f backend=%@",
                       matched ? "yes" : "no", screenId, score, threshold, backend)
        if !topText.isEmpty { line += " top=[\(topText)]" }
        if !note.isEmpty { line += " note=\(note)" }
        if !savedPath.isEmpty { line += " screenshot=\(savedPath)" }
        appendLog(line)
        return [
            "ok": true,
            "window_seconds": Int(windowSeconds),
            "recent_matched": recentMatched,
            "recent_match_count": sum.matchedCount,
            "recent_total": entries.count,
            "highest_screen": high?.screenId ?? "",
            "highest_score": high?.score ?? 0,
            "highest_backend": high?.backend ?? "",
            "highest_screenshot": high?.shot ?? "",
            "log": matchLogURL.path,
            "current_screenshot": savedPath,
        ]
    }

    func status() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        let sum = summaryLocked(now: now)
        let high = sum.highest
        return [
            "ok": true,
            "window_seconds": Int(windowSeconds),
            "recent_matched": sum.matchedCount > 0,
            "recent_match_count": sum.matchedCount,
            "recent_total": entries.count,
            "highest_screen": high?.screenId ?? "",
            "highest_score": high?.score ?? 0,
            "highest_backend": high?.backend ?? "",
            "highest_screenshot": high?.shot ?? "",
            "log": matchLogURL.path,
            "latest_screenshot": debugDir.appendingPathComponent("latest_match.jpg").path,
            "entries": entries.suffix(20).map { e -> [String: Any] in
                ["time": e.time.timeIntervalSince1970, "matched": e.matched, "screen_id": e.screenId,
                 "score": e.score, "backend": e.backend, "screenshot": e.screenshot]
            },
        ]
    }
}
