import Foundation

#if canImport(CoreML)
import CoreML
#endif
#if canImport(CoreAI)
import CoreAI
#endif

struct AIScreenPrediction {
    let backend: String
    let top: [(id: String, name: String, score: Double)]
    let threshold: Double
    let elapsedMs: Double
}

@available(iOS 27.0, *)
private final class CoreAIScreenRunner {
    private let function: AnyObject

    init(modelURL: URL) async throws {
        #if canImport(CoreAI)
        let model = try await AIModel(contentsOf: modelURL)
        guard let fn = try model.loadFunction(named: "main") else {
            throw NSError(domain: "M7ACoreAI", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "main function not found in aimodel"])
        }
        self.function = fn as AnyObject
        #else
        throw NSError(domain: "M7ACoreAI", code: 2,
                      userInfo: [NSLocalizedDescriptionKey: "CoreAI framework not available at compile time"])
        #endif
    }

    func run(floats: [Float]) async throws -> [Float] {
        #if canImport(CoreAI)
        guard let fn = function as? InferenceFunction else {
            throw NSError(domain: "M7ACoreAI", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "invalid InferenceFunction"])
        }
        var input = NDArray(shape: [1, 3, 216, 384], scalarType: .float32)
        var mutable = input.mutableView(as: Float.self)
        guard let elements = mutable.contiguousElements else {
            throw NSError(domain: "M7ACoreAI", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "non-contiguous input NDArray"])
        }
        let n = min(elements.count, floats.count)
        for i in 0..<n { elements[i] = floats[i] }
        var outputs = try await fn.run(inputs: ["image": input])
        guard let output = outputs.remove("scores")?.ndArray else {
            throw NSError(domain: "M7ACoreAI", code: 5,
                          userInfo: [NSLocalizedDescriptionKey: "scores output missing"])
        }
        let view = output.view(as: Float.self)
        guard let out = view.contiguousElements else {
            throw NSError(domain: "M7ACoreAI", code: 6,
                          userInfo: [NSLocalizedDescriptionKey: "non-contiguous output NDArray"])
        }
        var result = [Float](repeating: 0, count: out.count)
        for i in 0..<out.count { result[i] = out[i] }
        return result
        #else
        throw NSError(domain: "M7ACoreAI", code: 7,
                      userInfo: [NSLocalizedDescriptionKey: "CoreAI framework not available at compile time"])
        #endif
    }
}

private func sigmoid(_ x: Float) -> Double {
    1.0 / (1.0 + exp(-Double(x)))
}

actor ScreenAIService {
    static let shared = ScreenAIService()

    private var loaded = false
    private var loadError: String?
    private var classes: [String] = []
    private var names: [String] = []
    private var threshold: Double = 0.65
    private var backend = "none"
    private var coreAIRunner: AnyObject?
    private var coreMLModel: AnyObject?

    private var modelDir: URL? {
        guard let res = Bundle.main.resourceURL else { return nil }
        let dir = res.appendingPathComponent("ai-model", isDirectory: true)
        return FileManager.default.fileExists(atPath: dir.path) ? dir : nil
    }

    private func loadConfig() -> Bool {
        guard let dir = modelDir,
              let data = try? Data(contentsOf: dir.appendingPathComponent("model_config.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cls = obj["classes"] as? [String], !cls.isEmpty else {
            return false
        }
        classes = cls
        names = (obj["names"] as? [String]) ?? cls
        threshold = (obj["threshold"] as? Double) ?? ((obj["threshold"] as? NSNumber)?.doubleValue ?? 0.65)
        return true
    }

    private func load() async {
        if loaded { return }
        loaded = true
        guard loadConfig() else {
            loadError = "model_config.json missing in ai-model"
            LaunchTrace.trace("[ai] model config missing; AI disabled")
            return
        }
        guard let dir = modelDir else { loadError = "ai-model folder missing"; return }
        LaunchTrace.trace("[ai] loading model: classes=\(classes.count) threshold=\(threshold) dir=\(dir.path)")

        // 1) Prefer Core AI on iOS 27+ (M4/iPadOS 27), which schedules across ANE/GPU/CPU.
        if #available(iOS 27.0, *) {
            let candidate = dir.appendingPathComponent("screen_anchor_net.aimodel.bin", isDirectory: true)
            let plain = dir.appendingPathComponent("screen_anchor_net.aimodel", isDirectory: true)
            let src = FileManager.default.fileExists(atPath: candidate.path) ? candidate : plain
            if FileManager.default.fileExists(atPath: src.path) {
                do {
                    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("m7a-ai-runtime", isDirectory: true)
                    try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
                    let dst = tmp.appendingPathComponent("screen_anchor_net.aimodel", isDirectory: true)
                    if FileManager.default.fileExists(atPath: dst.path) { try FileManager.default.removeItem(at: dst) }
                    try FileManager.default.copyItem(at: src, to: dst)
                    let runner = try await CoreAIScreenRunner(modelURL: dst)
                    coreAIRunner = runner
                    backend = "coreai"
                    LaunchTrace.trace("[ai] Core AI model loaded (ANE/GPU/CPU)")
                } catch {
                    loadError = "coreai_load: \(error.localizedDescription)"
                    LaunchTrace.trace("[ai] Core AI load failed: \(error.localizedDescription); trying Core ML")
                }
            }
        }

        // 2) Core ML fallback (works on iOS 17+, uses ANE automatically for supported ops).
        if coreAIRunner == nil {
            #if canImport(CoreML)
            let compiled = dir.appendingPathComponent("screen_anchor_net.mlmodelc", isDirectory: true)
            if FileManager.default.fileExists(atPath: compiled.path) {
                do {
                    let cfg = MLModelConfiguration()
                    cfg.computeUnits = .all
                    let model = try MLModel(contentsOf: compiled, configuration: cfg)
                    coreMLModel = model
                    backend = "coreml"
                    loadError = nil
                    LaunchTrace.trace("[ai] Core ML model loaded (all compute units)")
                } catch {
                    loadError = "coreml_load: \(error.localizedDescription)"
                    LaunchTrace.trace("[ai] Core ML load failed: \(error.localizedDescription)")
                }
            } else {
                loadError = (loadError ?? "") + " mlmodelc_missing"
            }
            #else
            loadError = (loadError ?? "") + " coreml_not_compiled"
            #endif
        }
    }

    private func runCoreML(_ floats: [Float]) throws -> [Float] {
        #if canImport(CoreML)
        guard let model = coreMLModel as? MLModel else {
            throw NSError(domain: "M7ACoreML", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "coreml model not loaded"])
        }
        let shape: [NSNumber] = [3, 216, 384]
        let arr = try MLMultiArray(shape: shape, dataType: .float32)
        let count = 3 * 216 * 384
        let dst = arr.dataPointer.bindMemory(to: Float.self, capacity: count)
        for i in 0..<min(count, floats.count) { dst[i] = floats[i] }
        let provider = try MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(multiArray: arr)])
        let out = try model.prediction(from: provider)
        guard let scores = out.featureValue(for: "scores")?.multiArrayValue else {
            throw NSError(domain: "M7ACoreML", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "scores output missing"])
        }
        var result = [Float](repeating: 0, count: scores.count)
        for i in 0..<scores.count { result[i] = Float(truncating: scores[i]) }
        return result
        #else
        throw NSError(domain: "M7ACoreML", code: 3,
                      userInfo: [NSLocalizedDescriptionKey: "CoreML not available at compile time"])
        #endif
    }

    func status() async -> [String: Any] {
        await load()
        let available = coreAIRunner != nil || coreMLModel != nil
        return [
            "ok": true,
            "available": available,
            "backend": backend,
            "threshold": threshold,
            "classes": classes.count,
            "error": loadError ?? "",
            "opencv": OpenCVNative.version,
        ]
    }

    func classify(jpegData: Data) async -> [String: Any] {
        await load()
        guard coreAIRunner != nil || coreMLModel != nil else {
            return ["ok": false, "available": false, "error": loadError ?? "model_unavailable"]
        }
        let t0 = Date()
        do {
            let floats = try OpenCVNative.preprocessClassifier(jpegData: jpegData, width: 384, height: 216)
            var logits: [Float] = []
            var usedBackend = backend
            if #available(iOS 27.0, *), let runner = coreAIRunner as? CoreAIScreenRunner {
                do {
                    logits = try await runner.run(floats: floats)
                    usedBackend = "coreai"
                } catch {
                    LaunchTrace.trace("[ai] Core AI inference failed: \(error.localizedDescription); falling back Core ML")
                    loadError = "coreai_run: \(error.localizedDescription)"
                    coreAIRunner = nil
                    if coreMLModel == nil { throw error }
                }
            }
            if logits.isEmpty, coreMLModel != nil {
                logits = try runCoreML(floats)
                usedBackend = "coreml"
                backend = "coreml"
            }
            guard !logits.isEmpty else {
                return ["ok": false, "available": true, "backend": usedBackend, "error": "empty_scores"]
            }
            var scored: [(Int, Double)] = []
            for i in 0..<min(logits.count, classes.count) {
                scored.append((i, sigmoid(logits[i])))
            }
            scored.sort { $0.1 > $1.1 }
            let top = scored.prefix(6).map { idx, score -> [String: Any] in
                let cid = classes[idx]
                let name = idx < names.count ? names[idx] : cid
                return ["id": cid, "name": name, "score": score]
            }
            let ms = Date().timeIntervalSince(t0) * 1000.0
            return [
                "ok": true,
                "available": true,
                "backend": usedBackend,
                "threshold": threshold,
                "ms": ms,
                "top": Array(top),
            ]
        } catch {
            return ["ok": false, "available": true, "backend": backend, "error": error.localizedDescription]
        }
    }
}
