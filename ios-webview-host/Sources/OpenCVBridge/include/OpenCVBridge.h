#ifndef M7A_OPENCV_BRIDGE_H
#define M7A_OPENCV_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    float *data;
    size_t length;
    int width;
    int height;
    double min_val;
    double max_val;
    int min_x;
    int min_y;
    int max_x;
    int max_y;
    double elapsed_ms;
} M7ACVMatchResult;

int m7a_cv_available(void);
const char *m7a_cv_version(void);

/* Decode a frame image and insert it into the bounded decoded-frame cache. */
int m7a_cv_cache_frame(const char *key,
                       const uint8_t *bytes, size_t len,
                       char *err, size_t err_cap);

/* Decode a template image and run matchTemplate against a cached frame. */
int m7a_cv_match_cached(const char *frame_key,
                        const uint8_t *tpl_bytes, size_t tpl_len,
                        int method,
                        M7ACVMatchResult *out,
                        char *err, size_t err_cap);

void m7a_cv_free(void *ptr);

/* Decode JPEG/PNG, resize to out_w x out_h (INTER_AREA), RGB, NCHW float32
 * normalized as (x/255 - 0.5) / 0.5. */
int m7a_cv_preprocess_rgb_chw(const uint8_t *bytes, size_t len,
                              int out_w, int out_h,
                              float *out, size_t out_cap,
                              char *err, size_t err_cap);

#ifdef __cplusplus
}
#endif
#endif
