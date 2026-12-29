#import <Foundation/Foundation.h>
#include "OpenCVBridge.h"

#include <opencv2/core.hpp>
#include <opencv2/imgcodecs.hpp>
#include <opencv2/imgproc.hpp>

#include <algorithm>
#include <cstring>
#include <cstdlib>
#include <deque>
#include <mutex>
#include <string>
#include <unordered_map>

namespace {
struct CacheEntry {
    std::string key;
    cv::Mat mat;
};
std::mutex g_cache_mutex;
std::deque<CacheEntry> g_cache;
constexpr size_t kMaxCachedFrames = 4;

void set_err(char *err, size_t cap, const std::string &msg) {
    if (!err || cap == 0) return;
    size_t n = std::min(cap - 1, msg.size());
    std::memcpy(err, msg.data(), n);
    err[n] = '\0';
}

cv::Mat decode_image(const uint8_t *bytes, size_t len, const char *kind) {
    if (!bytes || len == 0) throw std::runtime_error(std::string(kind) + " image is empty");
    cv::Mat buf(1, static_cast<int>(len), CV_8U, const_cast<uint8_t *>(bytes));
    cv::Mat img = cv::imdecode(buf, cv::IMREAD_COLOR);
    if (img.empty()) throw std::runtime_error(std::string(kind) + " image decode failed");
    if (img.channels() == 4) cv::cvtColor(img, img, cv::COLOR_BGRA2BGR);
    return img;
}

int cv_method(int method) {
    if (method < 0 || method > 5) return -1;
    return method;
}
}  // namespace

extern "C" {

int m7a_cv_available(void) { return 1; }

const char *m7a_cv_version(void) { return CV_VERSION; }

int m7a_cv_cache_frame(const char *key,
                       const uint8_t *bytes, size_t len,
                       char *err, size_t err_cap) {
    try {
        if (!key || !*key) throw std::runtime_error("empty frame key");
        cv::Mat img = decode_image(bytes, len, "frame");
        std::lock_guard<std::mutex> lock(g_cache_mutex);
        for (auto &e : g_cache) {
            if (e.key == key) { e.mat = img; return 1; }
        }
        g_cache.push_back({std::string(key), img});
        while (g_cache.size() > kMaxCachedFrames) g_cache.pop_front();
        return 1;
    } catch (const cv::Exception &e) {
        set_err(err, err_cap, e.what());
    } catch (const std::exception &e) {
        set_err(err, err_cap, e.what());
    }
    return 0;
}

int m7a_cv_match_cached(const char *frame_key,
                        const uint8_t *tpl_bytes, size_t tpl_len,
                        int method,
                        M7ACVMatchResult *out,
                        char *err, size_t err_cap) {
    try {
        if (!frame_key || !*frame_key) throw std::runtime_error("empty frame key");
        if (!out) throw std::runtime_error("null result");
        int m = cv_method(method);
        if (m < 0) throw std::runtime_error("unsupported matchTemplate method");
        std::memset(out, 0, sizeof(*out));
        cv::Mat frame;
        {
            std::lock_guard<std::mutex> lock(g_cache_mutex);
            for (auto &e : g_cache) {
                if (e.key == frame_key) { frame = e.mat; break; }
            }
        }
        if (frame.empty()) throw std::runtime_error("frame_not_cached");
        cv::Mat tpl = decode_image(tpl_bytes, tpl_len, "template");
        if (tpl.cols > frame.cols || tpl.rows > frame.rows) {
            throw std::runtime_error("template_larger_than_frame");
        }
        cv::Mat result;
        const double t0 = cv::getTickCount();
        cv::matchTemplate(frame, tpl, result, m);
        const double elapsed_ms = (cv::getTickCount() - t0) * 1000.0 / cv::getTickFrequency();
        if (result.empty() || result.type() != CV_32F) throw std::runtime_error("empty result");
        cv::Mat cont = result.isContinuous() ? result : result.clone();
        const size_t count = cont.total();
        float *buf = static_cast<float *>(std::malloc(count * sizeof(float)));
        if (!buf) throw std::runtime_error("out of memory");
        std::memcpy(buf, cont.ptr<float>(0), count * sizeof(float));
        double minv = 0, maxv = 0;
        cv::Point minloc, maxloc;
        cv::minMaxLoc(cont, &minv, &maxv, &minloc, &maxloc);
        out->data = buf;
        out->length = count;
        out->width = cont.cols;
        out->height = cont.rows;
        out->min_val = minv;
        out->max_val = maxv;
        out->min_x = minloc.x;
        out->min_y = minloc.y;
        out->max_x = maxloc.x;
        out->max_y = maxloc.y;
        out->elapsed_ms = elapsed_ms;
        return 1;
    } catch (const cv::Exception &e) {
        set_err(err, err_cap, e.what());
    } catch (const std::exception &e) {
        set_err(err, err_cap, e.what());
    }
    return 0;
}

void m7a_cv_free(void *ptr) { std::free(ptr); }

int m7a_cv_preprocess_rgb_chw(const uint8_t *bytes, size_t len,
                              int out_w, int out_h,
                              float *out, size_t out_cap,
                              char *err, size_t err_cap) {
    try {
        if (!out || out_w <= 0 || out_h <= 0) throw std::runtime_error("invalid preprocessing output");
        const size_t need = static_cast<size_t>(3) * out_w * out_h;
        if (out_cap < need) throw std::runtime_error("preprocess buffer too small");
        cv::Mat img = decode_image(bytes, len, "classifier");
        cv::Mat resized;
        cv::resize(img, resized, cv::Size(out_w, out_h), 0, 0, cv::INTER_AREA);
        cv::Mat rgb;
        cv::cvtColor(resized, rgb, cv::COLOR_BGR2RGB);
        for (int y = 0; y < out_h; ++y) {
            const uint8_t *row = rgb.ptr<uint8_t>(y);
            for (int x = 0; x < out_w; ++x) {
                const int p = x * 3;
                for (int c = 0; c < 3; ++c) {
                    const float v = static_cast<float>(row[p + c]) / 255.0f;
                    out[(static_cast<size_t>(c) * out_h + y) * out_w + x] = (v - 0.5f) / 0.5f;
                }
            }
        }
        return 1;
    } catch (const cv::Exception &e) {
        set_err(err, err_cap, e.what());
    } catch (const std::exception &e) {
        set_err(err, err_cap, e.what());
    }
    return 0;
}

}  // extern "C"
