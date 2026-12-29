import Foundation

struct OpenCVMatchOutput {
    let data: Data
    let width: Int
    let height: Int
    let minVal: Double
    let maxVal: Double
    let minLoc: (Int, Int)
    let maxLoc: (Int, Int)
    let elapsedMs: Double
}

enum OpenCVNative {
    static var version: String {
        if let p = m7a_cv_version() { return String(cString: p) }
        return "unknown"
    }

    static var isAvailable: Bool { m7a_cv_available() != 0 }

    static func cacheFrame(key: String, jpegData: Data) throws {
        var err = [CChar](repeating: 0, count: 512)
        let ok = key.withCString { keyPtr in
            jpegData.withUnsafeBytes { raw in
                m7a_cv_cache_frame(keyPtr,
                                   raw.bindMemory(to: UInt8.self).baseAddress,
                                   jpegData.count,
                                   &err, err.count)
            }
        }
        if ok == 0 {
            throw NSError(domain: "M7AOpenCV", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: String(cString: err)])
        }
    }

    static func matchCached(frameKey: String, templateData: Data, method: Int) throws -> OpenCVMatchOutput {
        var err = [CChar](repeating: 0, count: 1024)
        var result = M7ACVMatchResult()
        let ok = frameKey.withCString { keyPtr in
            templateData.withUnsafeBytes { raw in
                m7a_cv_match_cached(keyPtr,
                                    raw.bindMemory(to: UInt8.self).baseAddress,
                                    templateData.count,
                                    Int32(method),
                                    &result,
                                    &err, err.count)
            }
        }
        guard ok != 0, let ptr = result.data else {
            throw NSError(domain: "M7AOpenCV", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: String(cString: err)])
        }
        defer { m7a_cv_free(ptr) }
        let data = Data(bytes: ptr, count: Int(result.length) * MemoryLayout<Float>.size)
        return OpenCVMatchOutput(
            data: data,
            width: Int(result.width),
            height: Int(result.height),
            minVal: result.min_val,
            maxVal: result.max_val,
            minLoc: (Int(result.min_x), Int(result.min_y)),
            maxLoc: (Int(result.max_x), Int(result.max_y)),
            elapsedMs: result.elapsed_ms
        )
    }

    static func preprocessClassifier(jpegData: Data, width: Int, height: Int) throws -> [Float] {
        let count = 3 * width * height
        var floats = [Float](repeating: 0, count: count)
        var err = [CChar](repeating: 0, count: 1024)
        let ok = jpegData.withUnsafeBytes { raw -> Int32 in
            floats.withUnsafeMutableBufferPointer { out in
                m7a_cv_preprocess_rgb_chw(raw.bindMemory(to: UInt8.self).baseAddress,
                                          jpegData.count,
                                          Int32(width), Int32(height),
                                          out.baseAddress, count,
                                          &err, err.count)
            }
        }
        guard ok != 0 else {
            throw NSError(domain: "M7AOpenCV", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: String(cString: err)])
        }
        return floats
    }
}
