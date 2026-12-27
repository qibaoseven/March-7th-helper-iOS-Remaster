import Foundation
import Vision
import UIKit

/// iOS 原生 Vision 文字识别（中文 + 英文）。
/// 作为内嵌 Python 版 RapidOCR 的推理后端，通过 LocalControlServer `/ocr` 端点暴露。
enum VisionOCR {
    static func recognize(base64PNG: String, languages: [String]) async -> [String: Any] {
        let raw = base64PNG.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = Data(base64Encoded: raw, options: .ignoreUnknownCharacters),
              let image = UIImage(data: data),
              let cg = image.cgImage else {
            return ["ok": false, "error": "invalid_image"]
        }
        let langs = languages.isEmpty ? ["zh-Hans", "en-US"] : languages
        return await withCheckedContinuation { (cont: CheckedContinuation<[String: Any], Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.recognitionLanguages = langs
                request.usesLanguageCorrection = false
                request.minimumTextHeight = 0.0
                let handler = VNImageRequestHandler(cgImage: cg, options: [:])
                do {
                    try handler.perform([request])
                    let w = Double(cg.width)
                    let h = Double(cg.height)
                    var results: [[String: Any]] = []
                    for obs in (request.results ?? []) {
                        guard let cand = obs.topCandidates(1).first else { continue }
                        let text = cand.string
                        if text.isEmpty { continue }
                        let bb = obs.boundingBox  // normalized, origin bottom-left
                        let x0 = Double(bb.minX) * w
                        let x1 = Double(bb.maxX) * w
                        let y0 = (1.0 - Double(bb.maxY)) * h
                        let y1 = (1.0 - Double(bb.minY)) * h
                        results.append([
                            "txt": text,
                            "score": Double(cand.confidence),
                            "box": [[x0, y0], [x1, y0], [x1, y1], [x0, y1]],
                        ])
                    }
                    results.sort { a, b in
                        let ab = (a["box"] as? [[Double]])?.first ?? [0, 0]
                        let bb = (b["box"] as? [[Double]])?.first ?? [0, 0]
                        if abs(ab[1] - bb[1]) > 8.0 { return ab[1] < bb[1] }
                        return ab[0] < bb[0]
                    }
                    cont.resume(returning: [
                        "ok": true,
                        "results": results,
                        "width": Int(cg.width),
                        "height": Int(cg.height),
                    ])
                } catch {
                    cont.resume(returning: ["ok": false, "error": "vision: \(error.localizedDescription)"])
                }
            }
        }
    }
}
