"""A compact OpenCV (cv2) compatibility layer for iOS / March7thAssistant.

Pure Python implementation on top of NumPy, SciPy.ndimage and Pillow.  It
covers the subset of cv2 used by March7thAssistant's automation, image
matching and reward code paths.  It is intentionally not a full OpenCV.
"""
from __future__ import annotations

import io as _io
import math as _math
import os as _os
import base64 as _b64
import hashlib as _hashlib
import json as _json
import time as _time
from typing import Iterable, Sequence

import numpy as _np
from PIL import Image as _Image, ImageOps as _ImageOps

try:  # scipy is bundled in the iOS native Python distribution
    from scipy import ndimage as _ndi
except Exception:  # pragma: no cover - graceful fallback
    _ndi = None
try:
    from scipy import fft as _sfft
except Exception:  # pragma: no cover - graceful fallback
    _sfft = None
import threading as _threading

__version__ = "4.13.0"

# ---------------------------------------------------------------------------
# Native OpenCV bridge (iOS host /cv/match_template). Falls back silently to
# the pure-Python SciPy implementation if the host or framework is unavailable.
# ---------------------------------------------------------------------------
_NATIVE_LOCK = _threading.Lock()
_NATIVE_KNOWN_FRAMES = set()
_NATIVE_FRAME_B64 = {}
_NATIVE_STATUS = None
_NATIVE_LAST_PROBE = 0.0
_NATIVE_STATS = {
    "native_calls": 0,
    "native_ok": 0,
    "native_failures": 0,
    "native_ms": 0.0,
    "last_error": "",
}


def _native_env():
    if _os.environ.get("M7A_CV_NATIVE", "1") == "0":
        return None
    port = _os.environ.get("M7A_HOST_PORT")
    token = _os.environ.get("M7A_HOST_TOKEN")
    if not port or not token:
        return None
    try:
        return int(port), str(token)
    except Exception:
        return None


def _native_http(path, payload, timeout=8.0):
    env = _native_env()
    if env is None:
        return None
    import http.client
    port, token = env
    body = _json.dumps(payload, ensure_ascii=False).encode("utf-8")
    headers = {
        "Host": "127.0.0.1:%d" % port,
        "Content-Type": "application/json",
        "Content-Length": str(len(body)),
        "X-M7A-Token": token,
        "Connection": "close",
    }
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        conn.request("POST", path, body=body, headers=headers)
        resp = conn.getresponse()
        data = resp.read()
        rh = {k.lower(): v for k, v in resp.getheaders()}
        return resp.status, rh, data
    finally:
        conn.close()


def _native_available():
    global _NATIVE_STATUS, _NATIVE_LAST_PROBE
    if _native_env() is None:
        return False
    if _NATIVE_STATUS is True:
        return True
    now = _time.monotonic()
    if now - _NATIVE_LAST_PROBE < 5.0:
        return False
    _NATIVE_LAST_PROBE = now
    try:
        res = _native_http("/cv/status", {}, timeout=2.0)
        if res is not None:
            status, _rh, data = res
            obj = _json.loads(data.decode("utf-8"))
            if status == 200 and obj.get("available"):
                _NATIVE_STATUS = True
                return True
    except Exception:
        pass
    return False


def native_stats():
    with _NATIVE_LOCK:
        out = dict(_NATIVE_STATS)
        out["native_available"] = _NATIVE_STATUS is True
        out["known_frames"] = len(_NATIVE_KNOWN_FRAMES)
    return out


def _native_encode(arr, *, frame=False):
    a = _to_ndarray(arr)
    if a.ndim == 2:
        if a.dtype != _np.uint8:
            a = _np.clip(a, 0, 255).astype(_np.uint8)
        img = _Image.fromarray(a, mode="L")
    elif a.ndim == 3:
        if a.shape[2] == 4:
            a = a[..., :3]
        if a.shape[2] != 3:
            raise ValueError("native encoder expects 1/3 channels")
        if a.dtype != _np.uint8:
            a = _np.clip(a, 0, 255).astype(_np.uint8)
        img = _Image.fromarray(_np.ascontiguousarray(a), mode="RGB")
    else:
        raise ValueError("native encoder expects 2D/3D image")
    buf = _io.BytesIO()
    if frame:
        img.save(buf, format="JPEG", quality=95, subsampling=0)
    else:
        img.save(buf, format="PNG", compress_level=3)
    return buf.getvalue()


def _native_frame_key(a):
    c = _np.ascontiguousarray(a)
    h = _hashlib.blake2b(c.view(_np.uint8), digest_size=10).hexdigest()
    return "%s:%s:%s" % (c.shape, c.dtype, h)


def _native_record_failure(msg):
    with _NATIVE_LOCK:
        _NATIVE_STATS["native_failures"] += 1
        _NATIVE_STATS["last_error"] = str(msg)[:300]


def _native_match_template(image, templ, method):
    if not _native_available():
        return None
    a = _to_ndarray(image)
    b = _to_ndarray(templ)
    if a.ndim not in (2, 3) or b.ndim not in (2, 3):
        return None
    if a.shape[0] < b.shape[0] or a.shape[1] < b.shape[1]:
        return None
    if a.ndim == 3 and a.shape[2] not in (3, 4):
        return None
    if b.ndim == 3 and b.shape[2] not in (1, 3, 4):
        return None
    key = _native_frame_key(a)
    with _NATIVE_LOCK:
        frame_b64 = _NATIVE_FRAME_B64.get(key)
        known = key in _NATIVE_KNOWN_FRAMES
    if frame_b64 is None:
        frame_b64 = _b64.b64encode(_native_encode(a, frame=True)).decode("ascii")
        with _NATIVE_LOCK:
            if len(_NATIVE_FRAME_B64) >= 6:
                _NATIVE_FRAME_B64.clear()
            _NATIVE_FRAME_B64[key] = frame_b64
    tpl_b64 = _b64.b64encode(_native_encode(b, frame=False)).decode("ascii")
    payload = {"frame_hash": key, "template_base64": tpl_b64, "method": int(method)}
    if not known:
        payload["frame_base64"] = frame_b64
    with _NATIVE_LOCK:
        _NATIVE_STATS["native_calls"] += 1
    try:
        res = _native_http("/cv/match_template", payload, timeout=10.0)
        if res is not None:
            status, rh, data = res
            if status != 200 or rh.get("x-m7a-cv-ok") != "1":
                # Host may have restarted or evicted the cached frame: retry once with frame data.
                if known and (b"frame_not_cached" in data or status != 200):
                    with _NATIVE_LOCK:
                        _NATIVE_KNOWN_FRAMES.discard(key)
                    payload["frame_base64"] = frame_b64
                    res = _native_http("/cv/match_template", payload, timeout=10.0)
            if res is not None and res[0] == 200 and res[1].get("x-m7a-cv-ok") == "1":
                status, rh, data = res
                ow, oh = [int(v) for v in rh["x-m7a-cv-shape"].split(",")]
                arr = _np.frombuffer(data, dtype="<f4", count=ow * oh).reshape((oh, ow)).copy()
                with _NATIVE_LOCK:
                    _NATIVE_KNOWN_FRAMES.add(key)
                    _NATIVE_STATS["native_ok"] += 1
                    try:
                        _NATIVE_STATS["native_ms"] += float(rh.get("x-m7a-cv-ms", "0"))
                    except Exception:
                        pass
                return arr
            snippet = data[:200] if res is not None else b""
            _native_record_failure(snippet)
    except Exception as exc:
        _native_record_failure(exc)
    return None

# ---------------------------------------------------------------------------
# Constants (kept compatible with OpenCV values)
# ---------------------------------------------------------------------------
CV_8U = 0
CV_8S = 1
CV_16U = 2
CV_16S = 3
CV_32S = 4
CV_32F = 5
CV_64F = 6
CV_32FC4 = 30

IMREAD_UNCHANGED = -1
IMREAD_GRAYSCALE = 0
IMREAD_COLOR = 1

INTER_NEAREST = 0
INTER_LINEAR = 1
INTER_CUBIC = 2
INTER_AREA = 3
INTER_LANCZOS4 = 4
INTER_LINEAR_EXACT = 5
INTER_NEAREST_EXACT = 6

BORDER_CONSTANT = 0
BORDER_REPLICATE = 1
BORDER_REFLECT = 2
BORDER_WRAP = 3
BORDER_REFLECT_101 = 4
BORDER_TRANSPARENT = 5
BORDER_DEFAULT = BORDER_REFLECT_101
BORDER_ISOLATED = 16

MORPH_ERODE = 0
MORPH_DILATE = 1
MORPH_OPEN = 2
MORPH_CLOSE = 3
MORPH_GRADIENT = 4
MORPH_TOPHAT = 5
MORPH_BLACKHAT = 6
MORPH_RECT = 0
MORPH_CROSS = 1
MORPH_ELLIPSE = 2

THRESH_BINARY = 0
THRESH_BINARY_INV = 1
THRESH_TRUNC = 2
THRESH_TOZERO = 3
THRESH_TOZERO_INV = 4
THRESH_OTSU = 8
THRESH_TRIANGLE = 16

TM_SQDIFF = 0
TM_SQDIFF_NORMED = 1
TM_CCORR = 2
TM_CCORR_NORMED = 3
TM_CCOEFF = 4
TM_CCOEFF_NORMED = 5

CC_STAT_LEFT = 0
CC_STAT_TOP = 1
CC_STAT_WIDTH = 2
CC_STAT_HEIGHT = 3
CC_STAT_AREA = 4

RETR_EXTERNAL = 0
RETR_LIST = 1
RETR_CCOMP = 2
RETR_TREE = 3
CHAIN_APPROX_NONE = 1
CHAIN_APPROX_SIMPLE = 2
CHAIN_APPROX_TC89_L1 = 3
CHAIN_APPROX_TC89_KCOS = 4

ROTATE_90_CLOCKWISE = 0
ROTATE_180 = 1
ROTATE_90_COUNTERCLOCKWISE = 2

HOUGH_GRADIENT = 3
REDUCE_SUM = 0
REDUCE_AVG = 1
REDUCE_MAX = 2
REDUCE_MIN = 3

COLOR_BGR2BGRA = 0
COLOR_RGB2RGBA = COLOR_BGR2BGRA
COLOR_BGRA2BGR = 1
COLOR_RGBA2RGB = COLOR_BGRA2BGR
COLOR_BGR2RGBA = 2
COLOR_RGB2BGRA = COLOR_BGR2RGBA
COLOR_RGBA2BGR = 3
COLOR_BGRA2RGB = COLOR_RGBA2BGR
COLOR_BGR2RGB = 4
COLOR_RGB2BGR = COLOR_BGR2RGB
COLOR_BGRA2RGBA = 5
COLOR_RGBA2BGRA = COLOR_BGRA2RGBA
COLOR_BGR2GRAY = 6
COLOR_RGB2GRAY = 7
COLOR_GRAY2BGR = 8
COLOR_GRAY2RGB = COLOR_GRAY2BGR
COLOR_BGRA2GRAY = 10
COLOR_RGBA2GRAY = 11
COLOR_GRAY2BGRA = 12
COLOR_GRAY2RGBA = COLOR_GRAY2BGRA
COLOR_BGR2HSV = 40
COLOR_RGB2HSV = 41
COLOR_HSV2BGR = 54
COLOR_HSV2RGB = 55
COLOR_BGR2YUV = 82
COLOR_RGB2YUV = 83
COLOR_YUV2BGR = 84
COLOR_YUV2RGB = 85


class error(Exception):
    """Equivalent of cv2.error."""


def _to_ndarray(src):
    if isinstance(src, _Image.Image):
        return _np.asarray(src)
    if isinstance(src, _np.ndarray):
        return src
    if hasattr(src, "__array_interface__") or hasattr(src, "numpy"):
        try:
            return _np.asarray(src)
        except Exception:
            pass
    return _np.asarray(src)


def _dtype_is_float(a):
    return _np.issubdtype(a.dtype, _np.floating)


def _round_clip(a, dtype):
    if _np.issubdtype(dtype, _np.integer):
        info = _np.iinfo(dtype)
        return _np.clip(_np.rint(a), info.min, info.max).astype(dtype)
    return a.astype(dtype)


def _clip01(a):
    return _np.clip(a, 0.0, 1.0)


# ---------------------------------------------------------------------------
# Color conversion
# ---------------------------------------------------------------------------
def cvtColor(src, code, dst=None, dstCn=None):
    img = _to_ndarray(src)
    if img.dtype != _np.uint8 and not _np.issubdtype(img.dtype, _np.floating):
        img = img.astype(_np.float32)

    def rgb_to_gray(x):
        r, g, b = x[..., 0].astype(_np.float32), x[..., 1].astype(_np.float32), x[..., 2].astype(_np.float32)
        y = 0.299 * r + 0.587 * g + 0.114 * b
        return _round_clip(y, img.dtype if _np.issubdtype(img.dtype, _np.integer) else _np.float32)

    if code in (COLOR_BGR2GRAY, COLOR_RGB2GRAY):
        other = _np.array([3, 2, 1]) if False else None
        if img.ndim == 2:
            return img.copy()
        if code == COLOR_BGR2GRAY:
            arr = img[..., ::-1] if img.shape[2] >= 3 else img
        else:
            arr = img
        return rgb_to_gray(arr if arr.shape[2] >= 3 else arr[..., :3])
    if code in (COLOR_BGRA2GRAY, COLOR_RGBA2GRAY):
        if img.ndim == 2:
            return img.copy()
        arr = img[..., :3]
        if code == COLOR_BGRA2GRAY:
            arr = arr[..., ::-1]
        return rgb_to_gray(arr)
    if code in (COLOR_BGR2RGB, COLOR_RGB2BGR):
        if img.ndim == 2:
            return img.copy()
        return _np.ascontiguousarray(img[..., ::-1] if img.shape[2] >= 3 else img.copy())
    if code in (COLOR_BGR2BGRA, COLOR_RGB2RGBA):
        if img.ndim == 2:
            out = img[..., None]
        else:
            out = img
        if out.shape[2] == 4:
            return out.copy()
        alpha = _np.full(out.shape[:2] + (1,), 255 if img.dtype == _np.uint8 else 1.0, img.dtype)
        return _np.ascontiguousarray(_np.concatenate([out, alpha], axis=2))
    if code in (COLOR_BGRA2BGR, COLOR_RGBA2RGB):
        if img.ndim == 2:
            return img.copy()
        return _np.ascontiguousarray(img[..., :3].copy())
    if code in (COLOR_BGR2RGBA, COLOR_RGB2BGRA):
        rgb = img[..., ::-1] if img.ndim == 3 and img.shape[2] >= 3 else img
        if rgb.ndim == 2:
            rgb = rgb[..., None]
        if rgb.shape[2] == 4:
            return _np.ascontiguousarray(rgb.copy())
        alpha = _np.full(rgb.shape[:2] + (1,), 255 if img.dtype == _np.uint8 else 1.0, img.dtype)
        return _np.ascontiguousarray(_np.concatenate([rgb, alpha], axis=2))
    if code in (COLOR_RGBA2BGR, COLOR_BGRA2RGB):
        if img.ndim == 2:
            return img.copy()
        return _np.ascontiguousarray(img[..., :3][..., ::-1] if img.shape[2] >= 3 else img.copy())
    if code in (COLOR_BGRA2RGBA, COLOR_RGBA2BGRA):
        if img.ndim == 2:
            return img.copy()
        return _np.ascontiguousarray(img[..., ::-1] if img.shape[2] == 4 else img[..., :3][..., ::-1])
    if code in (COLOR_GRAY2BGR, COLOR_GRAY2RGB):
        if img.ndim == 3 and img.shape[2] == 3:
            return img.copy()
        g = img if img.ndim == 2 else img[..., 0]
        return _np.ascontiguousarray(_np.repeat(g[..., None], 3, axis=2))
    if code in (COLOR_GRAY2BGRA, COLOR_GRAY2RGBA):
        g = img if img.ndim == 2 else img[..., 0]
        return _np.ascontiguousarray(_np.repeat(g[..., None], 4, axis=2))
    if code in (COLOR_BGR2HSV, COLOR_RGB2HSV):
        if img.ndim == 2:
            img = _np.repeat(img[..., None], 3, axis=2)
        arr = img[..., :3].astype(_np.float32)
        if code == COLOR_BGR2HSV:
            r, g, b = arr[..., 2], arr[..., 1], arr[..., 0]
        else:
            r, g, b = arr[..., 0], arr[..., 1], arr[..., 2]
        maxc = _np.max(arr, axis=2)
        minc = _np.min(arr, axis=2)
        delta = maxc - minc
        v = maxc
        s = _np.zeros_like(maxc)
        nz = maxc > 0
        s[nz] = delta[nz] / maxc[nz]
        h = _np.zeros_like(maxc)
        d = delta > 0
        # compute hue in degrees [0, 360)
        rm = d & (maxc == r)
        gm = d & (maxc == g) & ~rm
        bm = d & ~rm & ~gm
        h[rm] = (60.0 * (((g[rm] - b[rm]) / delta[rm]) % 6.0))
        h[gm] = 60.0 * ((b[gm] - r[gm]) / delta[gm] + 2.0)
        h[bm] = 60.0 * ((r[bm] - g[bm]) / delta[bm] + 4.0)
        if _dtype_is_float(img):
            out = _np.stack([h, s, v], axis=2).astype(_np.float32)
        else:
            hh = _np.mod(_np.rint(h / 2.0), 180.0)
            ss = _np.rint(s * 255.0)
            vv = _np.rint(v)
            out = _np.stack([hh, ss, vv], axis=2)
            out = _np.clip(out, 0, 255).astype(_np.uint8)
        return _np.ascontiguousarray(out)
    if code in (COLOR_HSV2BGR, COLOR_HSV2RGB):
        arr = img.astype(_np.float32)
        if _dtype_is_float(img):
            h = arr[..., 0] / 60.0
            s = arr[..., 1]
            v = arr[..., 2]
        else:
            h = arr[..., 0] * 2.0 / 60.0
            s = arr[..., 1] / 255.0
            v = arr[..., 2] / 255.0
        c = v * s
        x = c * (1.0 - _np.abs((h % 2.0) - 1.0))
        m = v - c
        z = _np.zeros_like(h)
        r = g = b = z
        idx = _np.floor(h).astype(int) % 6
        r = _np.where(idx == 0, c, _np.where(idx == 1, x, _np.where(idx == 2, z, _np.where(idx == 3, z, _np.where(idx == 4, x, c)))))
        g = _np.where(idx == 0, x, _np.where(idx == 1, c, _np.where(idx == 2, c, _np.where(idx == 3, x, _np.where(idx == 4, z, z)))))
        b = _np.where(idx == 0, z, _np.where(idx == 1, z, _np.where(idx == 2, x, _np.where(idx == 3, c, _np.where(idx == 4, c, x)))))
        rgb = _np.stack([r + m, g + m, b + m], axis=2)
        if _dtype_is_float(img):
            out = rgb.astype(_np.float32)
        else:
            out = _np.clip(_np.rint(rgb * 255.0), 0, 255).astype(_np.uint8)
        if code == COLOR_HSV2BGR:
            out = out[..., ::-1]
        return _np.ascontiguousarray(out)
    if code in (COLOR_BGR2YUV, COLOR_RGB2YUV):
        if img.ndim == 2:
            return img.copy()
        arr = img[..., :3].astype(_np.float32)
        if code == COLOR_BGR2YUV:
            r, g, b = arr[..., 2], arr[..., 1], arr[..., 0]
        else:
            r, g, b = arr[..., 0], arr[..., 1], arr[..., 2]
        y = 0.299 * r + 0.587 * g + 0.114 * b
        u = -0.147 * r - 0.289 * g + 0.436 * b + (128.0 if img.dtype == _np.uint8 else 0.0)
        v = 0.615 * r - 0.515 * g - 0.100 * b + (128.0 if img.dtype == _np.uint8 else 0.0)
        out = _np.stack([y, u, v], axis=2)
        if _dtype_is_float(img):
            return out.astype(_np.float32)
        return _np.clip(_np.rint(out), 0, 255).astype(_np.uint8)
    if code in (COLOR_YUV2BGR, COLOR_YUV2RGB):
        arr = img.astype(_np.float32)
        if img.dtype == _np.uint8:
            y, u, v = arr[..., 0], arr[..., 1] - 128.0, arr[..., 2] - 128.0
        else:
            y, u, v = arr[..., 0], arr[..., 1], arr[..., 2]
        r = y + 1.13983 * v
        g = y - 0.39465 * u - 0.58060 * v
        b = y + 2.03211 * u
        out = _np.stack([r, g, b], axis=2)
        if img.dtype == _np.uint8:
            out = _np.clip(_np.rint(out), 0, 255).astype(_np.uint8)
        else:
            out = out.astype(_np.float32)
        if code == COLOR_YUV2BGR:
            out = out[..., ::-1]
        return _np.ascontiguousarray(out)
    raise error(f"Unsupported cvtColor code {code}")


# ---------------------------------------------------------------------------
# Resize / border / rotation
# ---------------------------------------------------------------------------
def resize(src, dsize, dst=None, fx=0.0, fy=0.0, interpolation=INTER_LINEAR):
    img = _to_ndarray(src)
    h, w = img.shape[:2]
    if dsize is None or (isinstance(dsize, (tuple, list)) and (len(dsize) == 2 and (dsize[0] == 0 or dsize[1] == 0))):
        sx = fx if fx else 1.0
        sy = fy if fy else 1.0
        nw = max(1, int(round(w * sx)))
        nh = max(1, int(round(h * sy)))
    else:
        if isinstance(dsize, (tuple, list)):
            nw, nh = int(dsize[0]), int(dsize[1])
        else:
            nw = int(dsize)
            nh = int(round(h * nw / max(w, 1)))
    if nw == w and nh == h:
        return img.copy()

    scale_x = w / float(nw)
    scale_y = h / float(nh)

    if interpolation in (INTER_NEAREST, INTER_NEAREST_EXACT):
        # OpenCV's nearest mapping: src = floor(dst * src / dst_size)
        xs = _np.minimum((_np.arange(nw) * scale_x).astype(int), w - 1)
        ys = _np.minimum((_np.arange(nh) * scale_y).astype(int), h - 1)
        return _np.ascontiguousarray(img[ys][:, xs])

    if interpolation in (INTER_LINEAR, INTER_LINEAR_EXACT):
        # OpenCV bilinear mapping: src = (dst + 0.5) * scale - 0.5, clamped
        fxv = _np.clip((_np.arange(nw) + 0.5) * scale_x - 0.5, 0, w - 1)
        fyv = _np.clip((_np.arange(nh) + 0.5) * scale_y - 0.5, 0, h - 1)
        x0 = _np.floor(fxv).astype(int); x1 = _np.minimum(x0 + 1, w - 1)
        y0 = _np.floor(fyv).astype(int); y1 = _np.minimum(y0 + 1, h - 1)
        ax = (fxv - x0).astype(_np.float32); ay = (fyv - y0).astype(_np.float32)
        if img.ndim == 3:
            ax = ax[None, :, None]; ay = ay[:, None, None]
        else:
            ax = ax[None, :]; ay = ay[:, None]
        srcf = img.astype(_np.float32)
        a = srcf[y0][:, x0] * (1 - ay) * (1 - ax) + srcf[y0][:, x1] * (1 - ay) * ax
        b = srcf[y1][:, x0] * ay * (1 - ax) + srcf[y1][:, x1] * ay * ax
        out = a + b
        if _np.issubdtype(img.dtype, _np.integer):
            return _np.ascontiguousarray(_round_clip(out, img.dtype))
        return _np.ascontiguousarray(out.astype(img.dtype if _np.issubdtype(img.dtype, _np.floating) else _np.float32))

    if interpolation == INTER_AREA and scale_x >= 1.0 and scale_y >= 1.0 and (w * h <= 400000):
        # exact separable area averaging (weights from source pixel overlap)
        def _area_weights(src_n, dst_n):
            s = src_n / float(dst_n)
            k = _np.arange(src_n, dtype=_np.float64)[None, :]
            j = _np.arange(dst_n, dtype=_np.float64)[:, None]
            lo = j * s
            hi = (j + 1.0) * s
            ov = _np.maximum(0.0, _np.minimum(k + 1.0, hi) - _np.maximum(k, lo))
            # OpenCV uses half-pixel? its area kernel edges are at integer
            # source boundaries; normalize by interval width.
            W = ov / (hi - lo)
            return W.astype(_np.float32)
        Wy = _area_weights(h, nh); Wx = _area_weights(w, nw)
        srcf = img.astype(_np.float32)
        if srcf.ndim == 2:
            out = Wy @ srcf @ Wx.T
        else:
            tmp = _np.tensordot(Wy, srcf, axes=([1], [0]))       # (nh, w, C)
            out = _np.tensordot(Wx, tmp, axes=([1], [1]))        # (nw, nh, C)
            out = out.transpose(1, 0, 2)
        if _np.issubdtype(img.dtype, _np.integer):
            return _np.ascontiguousarray(_round_clip(out, img.dtype))
        return _np.ascontiguousarray(out.astype(img.dtype if _np.issubdtype(img.dtype, _np.floating) else _np.float32))

    if img.dtype == _np.uint8 and 2 <= img.ndim <= 3:
        try:
            pil = _Image.fromarray(img)
            resample = {
                INTER_CUBIC: _Image.Resampling.BICUBIC,
                INTER_AREA: _Image.Resampling.BOX,
                INTER_LANCZOS4: _Image.Resampling.LANCZOS,
            }.get(interpolation, _Image.Resampling.BILINEAR)
            out = _np.asarray(pil.resize((nw, nh), resample))
            return _np.ascontiguousarray(out)
        except Exception:
            pass

    if _ndi is not None:
        zoom = (nh / h, nw / w) + ((1,) if img.ndim == 3 else ())
        order = 3 if interpolation == INTER_CUBIC else 1
        out = _ndi.zoom(img.astype(_np.float32), zoom, order=order, mode="nearest", prefilter=False)
        out = _fix_size(out, nh, nw, _np.float32)
        return _round_clip(out, img.dtype) if _np.issubdtype(img.dtype, _np.integer) else out

    ys = _np.minimum((_np.arange(nh) * scale_y).astype(int), h - 1)
    xs = _np.minimum((_np.arange(nw) * scale_x).astype(int), w - 1)
    return _np.ascontiguousarray(img[ys][:, xs])

def _fix_size(out, nh, nw, dtype=None):
    out = out[:nh, :nw]
    if out.shape[0] != nh or out.shape[1] != nw:
        pad_h = max(0, nh - out.shape[0])
        pad_w = max(0, nw - out.shape[1])
        if pad_h or pad_w:
            pads = ((0, pad_h), (0, pad_w)) + (((0, 0),) if out.ndim == 3 else ())
            out = _np.pad(out, pads, mode="edge")
    if dtype is not None:
        out = out.astype(dtype, copy=False)
    return _np.ascontiguousarray(out)


def copyMakeBorder(src, top, bottom, left, right, borderType, dst=None, value=0):
    img = _to_ndarray(src)
    top, bottom, left, right = int(top), int(bottom), int(left), int(right)
    if borderType == BORDER_CONSTANT:
        mode = "constant"
        vals = value
    elif borderType == BORDER_REPLICATE:
        mode, vals = "edge", None
    elif borderType == BORDER_REFLECT:
        mode, vals = "symmetric", None
    elif borderType in (BORDER_REFLECT_101, BORDER_DEFAULT):
        mode, vals = "reflect", None
    elif borderType == BORDER_WRAP:
        mode, vals = "wrap", None
    else:
        mode, vals = "constant", value
    pads = ((top, bottom), (left, right)) + (((0, 0),) if img.ndim == 3 else ())
    if mode == "constant":
        if isinstance(vals, (tuple, list)) and img.ndim == 3:
            vals = tuple(vals) + ((vals[-1],) * max(0, img.shape[2] - len(vals)))
        out = _np.pad(img, pads, mode="constant", constant_values=vals)
    else:
        out = _np.pad(img, pads, mode=mode)
    return _np.ascontiguousarray(out)


def rotate(src, rotateCode):
    img = _to_ndarray(src)
    if rotateCode == ROTATE_90_CLOCKWISE:
        out = _np.rot90(img, k=-1, axes=(0, 1))
    elif rotateCode == ROTATE_180:
        out = _np.rot90(img, k=2, axes=(0, 1))
    elif rotateCode == ROTATE_90_COUNTERCLOCKWISE:
        out = _np.rot90(img, k=1, axes=(0, 1))
    else:
        raise error(f"Unsupported rotateCode {rotateCode}")
    return _np.ascontiguousarray(out)


# ---------------------------------------------------------------------------
# Filtering / arithmetic / thresholding
# ---------------------------------------------------------------------------
def _preserve_dtype(out, src):
    if _np.issubdtype(src.dtype, _np.integer):
        return _np.clip(_np.rint(out), 0, 255).astype(src.dtype) if src.dtype == _np.uint8 else _round_clip(out, src.dtype)
    return out.astype(src.dtype if _np.issubdtype(src.dtype, _np.floating) else _np.float32)


def blur(src, ksize, anchor=None, borderType=BORDER_DEFAULT):
    img = _to_ndarray(src)
    kw, kh = int(ksize[0]), int(ksize[1])
    if _ndi is not None:
        out = _ndi.uniform_filter(img.astype(_np.float32), size=(kh, kw, 1)[:img.ndim], mode="reflect")
    else:
        pad = _np.pad(img.astype(_np.float32), ((kh // 2, kh - kh // 2 - 1), (kw // 2, kw - kw // 2 - 1)), mode="edge")
        out = _np.zeros_like(img, dtype=_np.float32)
        for dy in range(kh):
            for dx in range(kw):
                out += pad[dy:dy + img.shape[0], dx:dx + img.shape[1]]
        out /= (kw * kh)
    return _np.ascontiguousarray(_preserve_dtype(out, img))


def GaussianBlur(src, ksize, sigmaX, sigmaY=None, dst=None, borderType=BORDER_DEFAULT):
    img = _to_ndarray(src)
    sx = float(sigmaX) if sigmaX and sigmaX > 0 else 0.0
    sy = float(sigmaY) if sigmaY and sigmaY > 0 else sx
    if (not sx) and ksize and ksize[0]:
        sx = 0.3 * ((int(ksize[0]) - 1) * 0.5 - 1) + 0.8
    if (not sy) and ksize and ksize[1]:
        sy = 0.3 * ((int(ksize[1]) - 1) * 0.5 - 1) + 0.8
    if not sx:
        sx = 1.0
    if not sy:
        sy = sx
    sigma = (sy, sx, 0)[:img.ndim]
    if _ndi is not None:
        out = _ndi.gaussian_filter(img.astype(_np.float32), sigma=sigma, mode="reflect")
    else:
        # separable box approximation as fallback
        out = img.astype(_np.float32)
        rad = max(1, int(round(3 * sx)))
        for axis, s in ((1, sx), (0, sy)):
            k = _np.exp(-0.5 * (_np.arange(-rad, rad + 1) / max(s, 1e-3)) ** 2)
            k /= k.sum()
            padw = [(0, 0)] * out.ndim
            padw[axis] = (rad, rad)
            p = _np.pad(out, padw, mode="edge")
            acc = _np.zeros_like(out)
            for i, wgt in enumerate(k):
                sl = [slice(None)] * out.ndim
                sl[axis] = slice(i, i + out.shape[axis])
                acc += wgt * p[tuple(sl)]
            out = acc
    return _np.ascontiguousarray(_preserve_dtype(out, img))


def medianBlur(src, ksize):
    img = _to_ndarray(src)
    k = int(ksize)
    if k % 2 == 0:
        k += 1
    if _ndi is not None:
        out = _ndi.median_filter(img, size=(k, k, 1)[:img.ndim], mode="reflect")
    else:
        pad = k // 2
        p = _np.pad(img, ((pad, pad), (pad, pad)) + (((0, 0),) if img.ndim == 3 else ()), mode="edge")
        stack = []
        for dy in range(k):
            for dx in range(k):
                stack.append(p[dy:dy + img.shape[0], dx:dx + img.shape[1]])
        out = _np.median(_np.stack(stack, axis=0), axis=0)
    return _np.ascontiguousarray(out.astype(img.dtype) if img.dtype == _np.uint8 else out)


def _conv2d_gray(a, kernel):
    a = a.astype(_np.float32); k = kernel.astype(_np.float32)
    if _ndi is not None:
        return _ndi.convolve(a, k, mode="nearest")
    # small-kernel fallback
    kh, kw = k.shape
    p = _np.pad(a, ((kh // 2, kh - kh // 2 - 1), (kw // 2, kw - kw // 2 - 1)), mode="edge")
    out = _np.zeros_like(a)
    for dy in range(kh):
        for dx in range(kw):
            if k[dy, dx]:
                out += k[dy, dx] * p[dy:dy + a.shape[0], dx:dx + a.shape[1]]
    return out


def Laplacian(src, ddepth, dst=None, ksize=1, scale=1, delta=0, borderType=BORDER_DEFAULT):
    img = _to_ndarray(src)
    if img.ndim == 3:
        img = cvtColor(img, COLOR_BGR2GRAY)
    if int(ksize) == 1:
        k = _np.array([[0, 1, 0], [1, -4, 1], [0, 1, 0]], dtype=_np.float32)
    else:
        k = _np.array([[2, 0, 2], [0, -8, 0], [2, 0, 2]], dtype=_np.float32)
    out = _conv2d_gray(img, k) * float(scale) + float(delta)
    if ddepth == CV_64F:
        return out.astype(_np.float64)
    if ddepth == CV_32F:
        return out.astype(_np.float32)
    if ddepth == CV_16S:
        return _np.clip(_np.rint(out), -32768, 32767).astype(_np.int16)
    return _np.clip(_np.rint(out), 0, 255).astype(_np.uint8)


def Sobel(src, ddepth, dx, dy, dst=None, ksize=3, scale=1, delta=0, borderType=BORDER_DEFAULT):
    img = _to_ndarray(src)
    a = img.astype(_np.float32)
    if img.ndim == 3:
        a = cvtColor(img, COLOR_BGR2GRAY).astype(_np.float32)
    kx = int(dx); ky = int(dy)
    if _ndi is not None:
        out = _np.zeros_like(a)
        if kx:
            out += _ndi.sobel(a, axis=1, mode="nearest") * (kx if kx > 0 else 1) * (1 if kx == 1 else 1)
            if kx < 0:
                out = -_ndi.sobel(a, axis=1, mode="nearest")
        if ky:
            oy = _ndi.sobel(a, axis=0, mode="nearest")
            if ky < 0:
                oy = -oy
            out += oy
        if abs(kx) > 1 or abs(ky) > 1:
            if abs(kx) > 1:
                out = _ndi.sobel(a, axis=1, mode="nearest") * kx
            if abs(ky) > 1:
                out = out + _ndi.sobel(a, axis=0, mode="nearest") * ky
        out *= float(scale)
        out += float(delta)
    else:
        kx_arr = _np.array([[-1, 0, 1], [-2, 0, 2], [-1, 0, 1]], dtype=_np.float32) if kx else _np.zeros((3, 3))
        ky_arr = _np.array([[-1, -2, -1], [0, 0, 0], [1, 2, 1]], dtype=_np.float32) if ky else _np.zeros((3, 3))
        out = _conv2d_gray(a, kx_arr * (kx if kx else 0) + ky_arr * (ky if ky else 0)) * scale + delta
    if ddepth == CV_16S:
        return _np.clip(_np.rint(out), -32768, 32767).astype(_np.int16)
    if ddepth == CV_64F:
        return out.astype(_np.float64)
    if ddepth == CV_32F:
        return out.astype(_np.float32)
    return _np.clip(_np.rint(out), 0, 255).astype(_np.uint8)


def reduce(src, dim, rtype, dst=None, dtype=CV_32F):
    img = _to_ndarray(src)
    if dim == 1:
        axis = 1
    elif dim == 0:
        axis = 0
    else:
        raise error(f"Unsupported reduce dim {dim}")
    if rtype == REDUCE_AVG:
        out = _np.mean(img.astype(_np.float32), axis=axis, keepdims=True)
    elif rtype == REDUCE_SUM:
        out = _np.sum(img.astype(_np.float32), axis=axis, keepdims=True)
    elif rtype == REDUCE_MAX:
        out = _np.max(img, axis=axis, keepdims=True)
    elif rtype == REDUCE_MIN:
        out = _np.min(img, axis=axis, keepdims=True)
    else:
        raise error(f"Unsupported reduce rtype {rtype}")
    if _np.issubdtype(img.dtype, _np.integer):
        return _round_clip(out, img.dtype)
    return out.astype(img.dtype if _np.issubdtype(img.dtype, _np.floating) else _np.float32)


def min(src1, src2, dst=None):
    a = _to_ndarray(src1); b = _to_ndarray(src2)
    return _np.minimum(a, b).astype(_np.result_type(a.dtype, b.dtype), copy=False)


def max(src1, src2, dst=None):
    a = _to_ndarray(src1); b = _to_ndarray(src2)
    return _np.maximum(a, b).astype(_np.result_type(a.dtype, b.dtype), copy=False)


def add(src1, src2, dst=None, mask=None, dtype=None):
    a = _to_ndarray(src1).astype(_np.float32); b = _to_ndarray(src2).astype(_np.float32)
    out = a + b
    if _np.issubdtype(_to_ndarray(src1).dtype, _np.integer):
        return _round_clip(out, _to_ndarray(src1).dtype)
    return out


def subtract(src1, src2, dst=None, mask=None, dtype=None):
    a = _to_ndarray(src1).astype(_np.float32); b = _to_ndarray(src2).astype(_np.float32)
    out = a - b
    if _np.issubdtype(_to_ndarray(src1).dtype, _np.integer):
        return _round_clip(out, _to_ndarray(src1).dtype)
    return out


def absdiff(src1, src2, dst=None):
    a = _to_ndarray(src1); b = _to_ndarray(src2)
    return _np.abs(a.astype(_np.float32) - b.astype(_np.float32)).astype(a.dtype if _np.issubdtype(a.dtype, _np.floating) else _np.uint8)


def addWeighted(src1, alpha, src2, beta, gamma, dst=None, dtype=None):
    a = _to_ndarray(src1).astype(_np.float32); b = _to_ndarray(src2).astype(_np.float32)
    out = a * float(alpha) + b * float(beta) + float(gamma)
    return _round_clip(out, _to_ndarray(src1).dtype) if _np.issubdtype(_to_ndarray(src1).dtype, _np.integer) else out


def split(m):
    img = _to_ndarray(m)
    if img.ndim == 2:
        return (img.copy(),)
    return tuple(_np.ascontiguousarray(img[..., i]) for i in range(img.shape[2]))


def merge(mv):
    arrs = [_to_ndarray(a) for a in mv]
    if len(arrs) == 1 and arrs[0].ndim == 2:
        return _np.ascontiguousarray(arrs[0])
    return _np.ascontiguousarray(_np.stack(arrs, axis=2))


def inRange(src, lowerb, upperb, dst=None):
    img = _to_ndarray(src)
    lo = _np.asarray(lowerb)
    hi = _np.asarray(upperb)
    if img.ndim == 3 and lo.ndim == 0:
        lo = _np.array([lo] * img.shape[2])
    if img.ndim == 3 and hi.ndim == 0:
        hi = _np.array([hi] * img.shape[2])
    if img.dtype == _np.uint8:
        lo = _np.clip(lo, 0, 255); hi = _np.clip(hi, 0, 255)
    mask = _np.all((img >= lo) & (img <= hi), axis=2) if img.ndim == 3 else ((img >= lo) & (img <= hi))
    return (mask.astype(_np.uint8) * 255)


def threshold(src, thresh, maxval, type, dst=None):
    img = _to_ndarray(src)
    flag = int(type)
    mode = flag & 7
    if flag & THRESH_OTSU and img.dtype == _np.uint8:
        hist, _ = _np.histogram(img.ravel(), bins=256, range=(0, 256))
        total = img.size
        sum_all = _np.dot(_np.arange(256), hist)
        sum_b = 0.0; w_b = 0.0; max_var = -1.0; best_t = int(thresh)
        for t in range(256):
            w_b += hist[t]
            if w_b == 0:
                continue
            w_f = total - w_b
            if w_f == 0:
                break
            sum_b += t * hist[t]
            m_b = sum_b / w_b
            m_f = (sum_all - sum_b) / w_f
            var = w_b * w_f * (m_b - m_f) ** 2
            if var > max_var:
                max_var = var
                best_t = t
        thresh = best_t
    if mode == THRESH_BINARY:
        out = _np.where(img > thresh, maxval, 0)
    elif mode == THRESH_BINARY_INV:
        out = _np.where(img > thresh, 0, maxval)
    elif mode == THRESH_TRUNC:
        out = _np.where(img > thresh, thresh, img)
    elif mode == THRESH_TOZERO:
        out = _np.where(img > thresh, img, 0)
    elif mode == THRESH_TOZERO_INV:
        out = _np.where(img > thresh, 0, img)
    else:
        raise error(f"Unsupported threshold type {type}")
    out = _round_clip(out, img.dtype) if _np.issubdtype(img.dtype, _np.integer) else out.astype(img.dtype)
    return float(thresh), _np.ascontiguousarray(out)


# ---------------------------------------------------------------------------
# Morphology
# ---------------------------------------------------------------------------
def getStructuringElement(shape, ksize, anchor=None):
    kw, kh = int(ksize[0]), int(ksize[1])
    if shape == MORPH_RECT:
        return _np.ones((kh, kw), dtype=_np.uint8)
    if shape == MORPH_CROSS:
        k = _np.zeros((kh, kw), dtype=_np.uint8)
        cx = kw // 2 if anchor is None else int(anchor[0])
        cy = kh // 2 if anchor is None else int(anchor[1])
        k[cy, :] = 1
        k[:, cx] = 1
        return k
    if shape == MORPH_ELLIPSE:
        yy, xx = _np.mgrid[0:kh, 0:kw]
        cx = (kw - 1) / 2.0 if anchor is None else float(anchor[0])
        cy = (kh - 1) / 2.0 if anchor is None else float(anchor[1])
        rx = max(cx, 0.5); ry = max(cy, 0.5)
        return (((xx - cx) / rx) ** 2 + ((yy - cy) / ry) ** 2 <= 1.0).astype(_np.uint8)
    raise error(f"Unsupported structuring element shape {shape}")


def _morph_op(src, op, kernel, iterations=1):
    img = _to_ndarray(src)
    if kernel is None:
        kernel = _np.ones((3, 3), dtype=_np.uint8)
    fp = _to_ndarray(kernel) != 0
    if fp.size == 0:
        return img.copy()
    it = max(1, int(iterations))
    a = img.astype(_np.float32)
    is_binary = img.dtype == _np.uint8 and img.ndim == 2 and _np.all((img == 0) | (img == 255))
    if _ndi is None:
        # fallback using numpy shifts for rectangular kernels
        kh, kw = fp.shape
        def dil(x):
            p = _np.pad(x, ((kh // 2, kh - kh // 2 - 1), (kw // 2, kw - kw // 2 - 1)), mode="constant")
            out = _np.zeros_like(x)
            for dy in range(kh):
                for dx in range(kw):
                    if fp[dy, dx]:
                        out = _np.maximum(out, p[dy:dy + x.shape[0], dx:dx + x.shape[1]])
            return out
        def ero(x):
            p = _np.pad(x, ((kh // 2, kh - kh // 2 - 1), (kw // 2, kw - kw // 2 - 1)), mode="constant", constant_values=_np.max(x) if x.size else 0)
            return -dil(-p)[kh // 2:kh // 2 + x.shape[0], kw // 2:kw // 2 + x.shape[1]]
        def one_dil(x):
            if is_binary:
                return _ndi_bin_dilate(x > 0, fp).astype(_np.uint8) * 255 if False else dil(x)
            return dil(x)
        # If ndi unavailable use dil/ero numpy fallback
        def do_erode(x, n):
            y = x
            for _ in range(n):
                y = ero(y)
            return y
        def do_dilate(x, n):
            y = x
            for _ in range(n):
                y = dil(y)
            return y
    else:
        if is_binary:
            b = img > 0
            def do_erode(x, n):
                y = x
                for _ in range(n):
                    y = _ndi.binary_erosion(y, structure=fp, border_value=0)
                return y.astype(_np.float32)
            def do_dilate(x, n):
                y = x
                for _ in range(n):
                    y = _ndi.binary_dilation(y, structure=fp, border_value=0)
                return y.astype(_np.float32)
            a = (img > 0).astype(_np.float32)
            # For binary OpenCV erode treats outside as 0 (default border constant 0)
            def do_erode_bin(x, n):
                y = x > 0.5
                for _ in range(n):
                    y = _ndi.binary_erosion(y, structure=fp, border_value=0)
                return y.astype(_np.float32) * 255.0
            def do_dilate_bin(x, n):
                y = x > 0.5
                for _ in range(n):
                    y = _ndi.binary_dilation(y, structure=fp, border_value=0)
                return y.astype(_np.float32) * 255.0
            ero = do_erode_bin; dil = do_dilate_bin
        else:
            def ero(x, n):
                y = x.astype(_np.float32)
                for _ in range(n):
                    y = _ndi.grey_erosion(y, footprint=fp, mode="constant", cval=0.0)
                return y
            def dil(x, n):
                y = x.astype(_np.float32)
                for _ in range(n):
                    y = _ndi.grey_dilation(y, footprint=fp, mode="constant", cval=0.0)
                return y
    if op == MORPH_ERODE:
        out = ero(a, it)
    elif op == MORPH_DILATE:
        out = dil(a, it)
    elif op == MORPH_OPEN:
        out = dil(ero(a, it), it)
    elif op == MORPH_CLOSE:
        out = ero(dil(a, it), it)
    elif op == MORPH_GRADIENT:
        out = np_sub(dil(a, it), ero(a, it))
    elif op == MORPH_TOPHAT:
        out = np_sub(a, dil(ero(a, it), it))
    elif op == MORPH_BLACKHAT:
        out = np_sub(ero(dil(a, it), it), a)
    else:
        raise error(f"Unsupported morphology op {op}")
    if is_binary and op in (MORPH_OPEN, MORPH_CLOSE, MORPH_GRADIENT, MORPH_TOPHAT, MORPH_BLACKHAT):
        out = _np.where(out > 127.5, 255.0, 0.0)
    return _np.ascontiguousarray(_preserve_dtype(out, img))


def np_sub(a, b):
    return a - b


def morphologyEx(src, op, kernel, dst=None, anchor=None, iterations=1, borderType=BORDER_CONSTANT, borderValue=0):
    return _morph_op(src, op, kernel, iterations)


# ---------------------------------------------------------------------------
# Histogram / integral images and template matching
# ---------------------------------------------------------------------------
def _integral_sum(a):
    # a: HxW float, returns window sums for each h,w
    ii = _np.zeros((a.shape[0] + 1, a.shape[1] + 1), dtype=_np.float64)
    ii[1:, 1:] = a.cumsum(0, dtype=_np.float64).cumsum(1, dtype=_np.float64)
    return ii


def _window_sums(ii, h, w):
    return ii[h:, w:] - ii[:-h, w:] - ii[h:, :-w] + ii[:-h, :-w]


def _fft_correlate2d(img, tpl):
    """Valid correlation: sum_{u,v} img[y+u, x+v] * tpl[u,v]."""
    H, W = img.shape
    h, w = tpl.shape
    if h > H or w > W:
        raise error("template is larger than image")
    ph, pw = H + h - 1, W + w - 1
    F = _np.fft.rfft2(img.astype(_np.float64), s=(ph, pw))
    T = _np.fft.rfft2(tpl[::-1, ::-1].astype(_np.float64), s=(ph, pw))
    out = _np.fft.irfft2(F * T, s=(ph, pw))
    return out[h - 1:H, w - 1:W]


def _fast_fft_correlate2d(img, tpl, workers=1):
    """float32 + SciPy pocketfft 模板相关；iOS 上比 NumPy float64 快约 8-12 倍。"""
    H, W = img.shape
    h, w = tpl.shape
    if h > H or w > W:
        raise error("template is larger than image")
    ph, pw = H + h - 1, W + w - 1
    a = _np.ascontiguousarray(img, dtype=_np.float32)
    b = _np.ascontiguousarray(tpl[::-1, ::-1], dtype=_np.float32)
    if _sfft is not None:
        F = _sfft.rfft2(a, s=(ph, pw), workers=workers, overwrite_x=True)
        T = _sfft.rfft2(b, s=(ph, pw), workers=workers, overwrite_x=True)
        out = _sfft.irfft2(F * T, s=(ph, pw), workers=workers)
    else:
        F = _np.fft.rfft2(a.astype(_np.float32), s=(ph, pw))
        T = _np.fft.rfft2(b.astype(_np.float32), s=(ph, pw))
        out = _np.fft.irfft2(F * T, s=(ph, pw))
    return out[h - 1:H, w - 1:W]


def _prep_match(u, v, mask=None):
    a = _to_ndarray(u)
    b = _to_ndarray(v)
    if a.ndim == 3 and a.shape[2] == 4:
        a = a[..., :3]
    if b.ndim == 3 and b.shape[2] == 4:
        b = b[..., :3]
    ha, wa = a.shape[:2]; hb, wb = b.shape[:2]
    if ha < hb or wa < wb:
        raise error("template image is larger than source image")
    a = a.astype(_np.float64)
    b = b.astype(_np.float64)
    if a.ndim == 2:
        a = a[..., None]
    if b.ndim == 2:
        b = b[..., None]
    if a.shape[2] != b.shape[2]:
        if a.shape[2] == 1 and b.shape[2] >= 3:
            a = _np.repeat(a, b.shape[2], axis=2)
        elif b.shape[2] == 1 and a.shape[2] >= 3:
            b = _np.repeat(b, a.shape[2], axis=2)
        else:
            a = a[..., :min(a.shape[2], b.shape[2])]
            b = b[..., :min(a.shape[2], b.shape[2])]
    m = None
    if mask is not None:
        m = _to_ndarray(mask).astype(_np.float64)
        if m.ndim == 3:
            m = m.mean(axis=2)
        if m.shape[:2] != (hb, wb):
            m = _np.resize(m, (hb, wb))
        if m.max() > 1.0:
            m = m / 255.0
        m = _np.clip(m, 0.0, 1.0)
    return a, b, m


def matchTemplate(image, templ, method, result=None, mask=None):
    if mask is None and method in (TM_SQDIFF, TM_SQDIFF_NORMED, TM_CCORR, TM_CCORR_NORMED, TM_CCOEFF, TM_CCOEFF_NORMED):
        try:
            native = _native_match_template(image, templ, method)
            if native is not None:
                if result is not None:
                    result[...] = native
                    return result
                return native
        except Exception as _native_exc:
            _native_record_failure(_native_exc)
    a, b, m = _prep_match(image, templ, mask)
    H, W, C = a.shape; h, w, _ = b.shape
    oh, ow = H - h + 1, W - w + 1
    # correlation sum over channels
    corr = _np.zeros((oh, ow), dtype=_np.float32)
    if m is None:
        # 模板匹配绝大多数时间为整帧 3 通道 FFT：用 float32 + SciPy（主线程多核，工作线程单核避免过订阅）。
        workers = -1 if _threading.current_thread() is _threading.main_thread() else 1
        a32 = a.astype(_np.float32, copy=False)
        b32 = b.astype(_np.float32, copy=False)
        for c in range(C):
            corr += _fast_fft_correlate2d(a32[..., c], b32[..., c], workers=workers)
        corr64 = corr.astype(_np.float64)
        # 通道求和后再做积分图，把 3 通道 × 2 次积分图减少为 2 次，结果与逐通道求和等价。
        if C == 1:
            sum_channels = a32[..., 0]
            sq_channels = a32[..., 0] * a32[..., 0]
        else:
            sum_channels = a32.sum(axis=2)
            sq_channels = (a32 * a32).sum(axis=2)
        ii = _integral_sum(sum_channels); ii2 = _integral_sum(sq_channels)
        sumI = _window_sums(ii, h, w)
        sumI2 = _window_sums(ii2, h, w)
        corr = corr64
        N = float(h * w * C)
        sumT = float(_np.sum(b))
        sumT2 = float(_np.sum(b * b))
        if method == TM_SQDIFF:
            res = sumI2 - 2.0 * corr + sumT2
        elif method == TM_SQDIFF_NORMED:
            den = _np.sqrt(_np.maximum(sumI2 * sumT2, 0.0))
            res = _np.divide(sumI2 - 2.0 * corr + sumT2, den, out=_np.zeros_like(den), where=den > 1e-12)
        elif method == TM_CCORR:
            res = corr
        elif method == TM_CCORR_NORMED:
            den = _np.sqrt(_np.maximum(sumI2 * sumT2, 0.0))
            res = _np.divide(corr, den, out=_np.zeros_like(den), where=den > 1e-12)
        elif method == TM_CCOEFF:
            res = corr - (sumI * sumT) / N
        elif method == TM_CCOEFF_NORMED:
            num = corr - (sumI * sumT) / N
            varI = _np.maximum(sumI2 - (sumI * sumI) / N, 0.0)
            varT = max(sumT2 - (sumT * sumT) / N, 0.0)
            den = _np.sqrt(_np.maximum(varI * varT, 0.0))
            res = _np.divide(num, den, out=_np.zeros_like(den), where=den > 1e-9)
        else:
            raise error(f"Unsupported matchTemplate method {method}")
    else:
        # Masked normalized correlation.  Mask values are 0..1.
        sumM = float(_np.sum(m))
        if sumM <= 1e-12:
            return _np.zeros((oh, ow), dtype=_np.float32)
        corr = _np.zeros((oh, ow), dtype=_np.float64)
        sumI = _np.zeros((oh, ow), dtype=_np.float64)
        sumI2 = _np.zeros((oh, ow), dtype=_np.float64)
        sumW = _np.zeros((oh, ow), dtype=_np.float64)
        for c in range(C):
            corr += _fft_correlate2d(a[..., c], b[..., c] * m)
            sumI += _fft_correlate2d(a[..., c], m)
            sumI2 += _fft_correlate2d(a[..., c] * a[..., c], m)
            sumW += _fft_correlate2d(_np.ones_like(a[..., c]), m)
        sumT = float(_np.sum(b * m[..., None]))
        sumT2 = float(_np.sum((b * b) * m[..., None]))
        n = _np.maximum(sumW, 1e-12)
        if method == TM_SQDIFF:
            res = sumI2 - 2.0 * corr + sumT2
        elif method == TM_SQDIFF_NORMED:
            den = _np.sqrt(_np.maximum(sumI2 * sumT2, 0.0))
            res = _np.divide(sumI2 - 2.0 * corr + sumT2, den, out=_np.zeros_like(den), where=den > 1e-12)
        elif method == TM_CCORR:
            res = corr
        elif method == TM_CCORR_NORMED:
            den = _np.sqrt(_np.maximum(sumI2 * sumT2, 0.0))
            res = _np.divide(corr, den, out=_np.zeros_like(den), where=den > 1e-12)
        elif method == TM_CCOEFF:
            res = corr - (sumI * sumT) / n
        elif method == TM_CCOEFF_NORMED:
            num = corr - (sumI * sumT) / n
            varI = _np.maximum(sumI2 - (sumI * sumI) / n, 0.0)
            varT = max(sumT2 - (sumT * sumT) / max(C * sumM, 1e-12), 0.0)
            den = _np.sqrt(_np.maximum(varI * varT, 0.0))
            res = _np.divide(num, den, out=_np.zeros_like(den), where=den > 1e-9)
        else:
            raise error(f"Unsupported matchTemplate method {method}")
    return _np.ascontiguousarray(res.astype(_np.float32))


def minMaxLoc(src, mask=None):
    a = _to_ndarray(src)
    if a.ndim > 2:
        a = a[..., 0]
    if mask is not None:
        m = _to_ndarray(mask) != 0
        vals = _np.where(m, a, _np.nan)
    else:
        vals = a
    if vals.size == 0 or _np.all(_np.isnan(vals)):
        raise error("minMaxLoc: empty input")
    if mask is not None:
        min_val = _np.nanmin(vals); max_val = _np.nanmax(vals)
        min_idx = _np.unravel_index(_np.nanargmin(vals), a.shape)
        max_idx = _np.unravel_index(_np.nanargmax(vals), a.shape)
    else:
        flat = a.ravel()
        imin = int(_np.argmin(flat)); imax = int(_np.argmax(flat))
        min_idx = _np.unravel_index(imin, a.shape); max_idx = _np.unravel_index(imax, a.shape)
        min_val = float(flat[imin]); max_val = float(flat[imax])
    return (float(min_val), float(max_val), (int(min_idx[1]), int(min_idx[0])), (int(max_idx[1]), int(max_idx[0])))


# ---------------------------------------------------------------------------
# Connected components / contours
# ---------------------------------------------------------------------------
def _binary_mask(image):
    a = _to_ndarray(image)
    if a.ndim == 3:
        a = a[..., 0]
    if a.dtype != _np.bool_:
        a = a != 0
    return a


def connectedComponentsWithStats(image, connectivity=8, ltype=CV_32S):
    mask = _binary_mask(image)
    if _ndi is None:
        raise error("scipy.ndimage is required for connectedComponentsWithStats")
    if connectivity == 4:
        struct = _np.array([[0, 1, 0], [1, 1, 1], [0, 1, 0]], dtype=_np.uint8)
    else:
        struct = _np.ones((3, 3), dtype=_np.uint8)
    labels, num = _ndi.label(mask, structure=struct)
    stats = _np.zeros((num + 1, 5), dtype=_np.int32)
    centroids = _np.zeros((num + 1, 2), dtype=_np.float64)
    if num:
        objs = _ndi.find_objects(labels)
        ys, xs = _np.nonzero(labels) if False else (None, None)
        # Vectorized area and centroid sums
        flat = labels.ravel()
        counts = _np.bincount(flat, minlength=num + 1)
        yy, xx = _np.indices(labels.shape)
        sum_y = _np.bincount(flat, weights=yy.ravel(), minlength=num + 1)
        sum_x = _np.bincount(flat, weights=xx.ravel(), minlength=num + 1)
        for lab in range(1, num + 1):
            sl = objs[lab - 1]
            if sl is None:
                continue
            ys0, xs0 = sl
            stats[lab, CC_STAT_TOP] = ys0.start
            stats[lab, CC_STAT_LEFT] = xs0.start
            stats[lab, CC_STAT_HEIGHT] = ys0.stop - ys0.start
            stats[lab, CC_STAT_WIDTH] = xs0.stop - xs0.start
            stats[lab, CC_STAT_AREA] = counts[lab]
            if counts[lab]:
                centroids[lab, 0] = sum_x[lab] / counts[lab]
                centroids[lab, 1] = sum_y[lab] / counts[lab]
    if ltype == CV_32S:
        labels = labels.astype(_np.int32)
    return int(num + 1), labels, stats, centroids


def _convex_hull(points):
    """Andrew monotone chain; points: Nx2 int array."""
    pts = sorted(set(map(tuple, points.tolist())))
    if len(pts) <= 1:
        return _np.array(pts, dtype=_np.int32)
    def cross(o, a, b):
        return (a[0] - o[0]) * (b[1] - o[1]) - (a[1] - o[1]) * (b[0] - o[0])
    lower = []
    for p in pts:
        while len(lower) >= 2 and cross(lower[-2], lower[-1], p) <= 0:
            lower.pop()
        lower.append(p)
    upper = []
    for p in reversed(pts):
        while len(upper) >= 2 and cross(upper[-2], upper[-1], p) <= 0:
            upper.pop()
        upper.append(p)
    hull = lower[:-1] + upper[:-1]
    return _np.array(hull, dtype=_np.int32)


def findContours(image, mode, method, contours=None, hierarchy=None, offset=(0, 0)):
    mask = _binary_mask(image)
    if _ndi is None:
        raise error("scipy.ndimage is required for findContours")
    labels, num = _ndi.label(mask, structure=_np.ones((3, 3), dtype=_np.uint8))
    out = []
    ox, oy = int(offset[0]), int(offset[1])
    for lab in range(1, num + 1):
        ys, xs = _np.nonzero(labels == lab)
        if xs.size == 0:
            continue
        pts = _np.stack([xs, ys], axis=1)
        if method == CHAIN_APPROX_SIMPLE:
            hull = _convex_hull(pts)
        else:
            # sample boundary pixels ordered by angle around centroid; keep
            # only boundary pixels (4-neighbour differs) to limit size.
            if xs.size > 4000:
                idx = _np.linspace(0, xs.size - 1, 4000).astype(int)
                pts = pts[idx]
            hull = _convex_hull(pts)
        if offset != (0, 0):
            hull = hull + _np.array([ox, oy], dtype=_np.int32)
        contour = hull.astype(_np.int32).reshape(-1, 1, 2)
        out.append(contour)
    n = len(out)
    hier = _np.full((1, max(n, 0), 4), -1, dtype=_np.int32)
    for i in range(n):
        hier[0, i, 0] = i - 1 if i > 0 else -1
        hier[0, i, 1] = i + 1 if i + 1 < n else -1
    return out, hier


def contourArea(contour, oriented=False):
    pts = _to_ndarray(contour).reshape(-1, 2).astype(_np.float64)
    if len(pts) < 3:
        return 0.0
    x = pts[:, 0]; y = pts[:, 1]
    area = 0.5 * float(_np.sum(x * _np.roll(y, -1) - _np.roll(x, -1) * y))
    return area if oriented else abs(area)


def arcLength(curve, closed):
    pts = _to_ndarray(curve).reshape(-1, 2).astype(_np.float64)
    if len(pts) < 2:
        return 0.0
    d = _np.diff(pts, axis=0)
    total = float(_np.sum(_np.hypot(d[:, 0], d[:, 1])))
    if closed:
        total += float(_np.hypot(*(pts[0] - pts[-1])))
    return total


def boundingRect(array):
    pts = _to_ndarray(array).reshape(-1, 2)
    x0, y0 = int(_np.min(pts[:, 0])), int(_np.min(pts[:, 1]))
    x1, y1 = int(_np.max(pts[:, 0])), int(_np.max(pts[:, 1]))
    return (x0, y0, x1 - x0 + 1, y1 - y0 + 1)


def approxPolyDP(curve, epsilon, closed, dst=None):
    pts = _to_ndarray(curve).reshape(-1, 2)
    if len(pts) <= 4:
        return pts.reshape(-1, 1, 2).astype(_np.int32)
    # Douglas-Peucker recursion
    def dp(p):
        if len(p) < 3:
            return p
        start, end = p[0].astype(float), p[-1].astype(float)
        line = end - start
        norm = _np.hypot(*line)
        if norm < 1e-9:
            dist = _np.hypot(p[:, 0] - start[0], p[:, 1] - start[1])
        else:
            dist = _np.abs(line[0] * (p[:, 1] - start[1]) - line[1] * (p[:, 0] - start[0])) / norm
        idx = int(_np.argmax(dist))
        if dist[idx] > epsilon:
            left = dp(p[:idx + 1]); right = dp(p[idx:])
            return _np.vstack([left[:-1], right])
        return _np.vstack([p[0], p[-1]])
    res = dp(pts.astype(float))
    return _np.rint(res).astype(_np.int32).reshape(-1, 1, 2)


def convexHull(points, clockwise=False, returnPoints=True):
    pts = _to_ndarray(points).reshape(-1, 2).astype(_np.int32)
    hull = _convex_hull(pts)
    if returnPoints:
        return hull.reshape(-1, 1, 2)
    # indices into input
    idx = []
    s = {tuple(p): i for i, p in enumerate(pts.tolist())}
    for p in hull.tolist():
        if tuple(p) in s:
            idx.append([s[tuple(p)]])
    return _np.array(idx, dtype=_np.int32)


def isContourConvex(contour):
    pts = _to_ndarray(contour).reshape(-1, 2).astype(float)
    if len(pts) < 3:
        return False
    sign = 0
    for i in range(len(pts)):
        p0 = pts[i]; p1 = pts[(i + 1) % len(pts)]; p2 = pts[(i + 2) % len(pts)]
        z = (p1[0] - p0[0]) * (p2[1] - p1[1]) - (p1[1] - p0[1]) * (p2[0] - p1[0])
        if abs(z) < 1e-9:
            continue
        if sign == 0:
            sign = 1 if z > 0 else -1
        elif (z > 0) != (sign > 0):
            return False
    return True


def moments(array, binaryImage=False):
    a = _to_ndarray(array)
    if a.ndim == 3:
        a = cvtColor(a, COLOR_BGR2GRAY)
    if binaryImage:
        a = (a != 0).astype(float)
    a = a.astype(float)
    y, x = _np.indices(a.shape, dtype=float)
    m00 = a.sum()
    out = {"m00": m00, "m01": (a * y).sum(), "m10": (a * x).sum(),
           "m11": (a * x * y).sum(), "m02": (a * y * y).sum(), "m20": (a * x * x).sum(),
           "m21": (a * x * x * y).sum(), "m12": (a * x * y * y).sum(),
           "m03": (a * y ** 3).sum(), "m30": (a * x ** 3).sum()}
    if m00:
        out["mu20"] = out["m20"] - out["m10"] ** 2 / m00
        out["mu02"] = out["m02"] - out["m01"] ** 2 / m00
        out["mu11"] = out["m11"] - out["m10"] * out["m01"] / m00
    else:
        out["mu20"] = out["mu02"] = out["mu11"] = 0.0
    return out


# ---------------------------------------------------------------------------
# HoughCircles (simple gradient-vote implementation)
# ---------------------------------------------------------------------------
def HoughCircles(image, method, dp, minDist, param1=100, param2=100,
                 minRadius=0, maxRadius=0):
    if method != HOUGH_GRADIENT:
        raise error("Only HOUGH_GRADIENT is supported")
    img = _to_ndarray(image)
    if img.ndim == 3:
        img = cvtColor(img, COLOR_BGR2GRAY)
    a = img.astype(_np.float32)
    h, w = a.shape
    if _ndi is not None:
        gx = _ndi.sobel(a, axis=1, mode="nearest")
        gy = _ndi.sobel(a, axis=0, mode="nearest")
    else:
        gx = _np.zeros_like(a); gy = _np.zeros_like(a)
        gx[:, 1:-1] = a[:, 2:] - a[:, :-2]
        gy[1:-1, :] = a[2:, :] - a[:-2, :]
    mag = _np.hypot(gx, gy)
    thr = max(float(param1) * 0.5, float(_np.percentile(mag, 90)) if mag.size else 1.0)
    ys, xs = _np.nonzero(mag >= thr)
    if xs.size == 0:
        return None
    # cap votes for speed on large images
    if xs.size > 4000:
        sel = _np.linspace(0, xs.size - 1, 4000).astype(int)
        xs, ys = xs[sel], ys[sel]
    rmin = int(max(1, minRadius))
    rmax = int(maxRadius) if maxRadius and maxRadius > 0 else max(h, w)
    rmax = min(rmax, max(h, w))
    if rmax < rmin:
        return None
    acc = _np.zeros((h, w), dtype=_np.float32)
    nx = gx[ys, xs] / _np.maximum(mag[ys, xs], 1e-6)
    ny = gy[ys, xs] / _np.maximum(mag[ys, xs], 1e-6)
    radii = range(rmin, rmax + 1, max(1, int(round(max(1.0, dp - 0.5)))))
    rlist = list(radii)[:60]
    for r in rlist:
        for sign in (1.0, -1.0):
            cx = _np.rint(xs + sign * nx * r).astype(int)
            cy = _np.rint(ys + sign * ny * r).astype(int)
            ok = (cx >= 0) & (cx < w) & (cy >= 0) & (cy < h)
            _np.add.at(acc, (cy[ok], cx[ok]), 1.0)
    if acc.max() <= 0:
        return None
    # smooth accumulator lightly
    if _ndi is not None:
        accs = _ndi.gaussian_filter(acc, sigma=1.0)
    else:
        accs = acc
    thresh = max(float(param2), 1.0)
    maxc = float(accs.max())
    thresh = min(thresh, maxc)
    out = []
    work = accs.copy()
    for _ in range(64):
        idx = int(_np.argmax(work))
        val = float(work.ravel()[idx])
        if val < thresh:
            break
        cy, cx = divmod(idx, w)
        # find radius with best score around centre by simple re-vote isn't
        # stored separately; estimate from radius range using support count.
        r_est = int(round(min(rlist) if len(rlist) == 1 else (min(rlist) + max(rlist)) / 2))
        out.append([float(cx), float(cy), float(r_est)])
        y0 = max(0, cy - int(minDist)); y1 = min(h, cy + int(minDist) + 1)
        x0 = max(0, cx - int(minDist)); x1 = min(w, cx + int(minDist) + 1)
        work[y0:y1, x0:x1] = 0
        if len(out) >= 32:
            break
    if not out:
        return None
    return _np.array(out, dtype=_np.float32).reshape(1, len(out), 3)


# ---------------------------------------------------------------------------
# QRCodeDetector (optional backend; graceful no-op without a decoder)
# ---------------------------------------------------------------------------
class QRCodeDetector:
    def __init__(self):
        pass

    def detect(self, img, points=None):
        return False, None

    def detectAndDecode(self, img, points=None):
        return "", None, None

    def detectMulti(self, img, points=None):
        return False, None

    def decode(self, img, points=None):
        return "", None


# ---------------------------------------------------------------------------
# Image I/O
# ---------------------------------------------------------------------------
def _pil_to_bgr(pil, flags):
    if flags == IMREAD_UNCHANGED:
        if pil.mode == "RGBA":
            return _np.asarray(pil)[..., [2, 1, 0, 3]].copy()
        if pil.mode == "RGB":
            return _np.asarray(pil)[..., ::-1].copy()
        return _np.asarray(pil).copy()
    if flags == IMREAD_GRAYSCALE:
        return _np.asarray(pil.convert("L")).copy()
    if pil.mode == "RGBA":
        return _np.asarray(pil.convert("RGB"))[..., ::-1].copy()
    return _np.asarray(pil.convert("RGB"))[..., ::-1].copy()


def imdecode(buf, flags):
    try:
        if isinstance(buf, (bytes, bytearray, memoryview)):
            data = bytes(buf)
        else:
            data = bytes(_to_ndarray(buf).astype(_np.uint8).ravel().tolist())
        pil = _Image.open(_io.BytesIO(data))
        try:
            pil = _ImageOps.exif_transpose(pil)
        except Exception:
            pass
        arr = _pil_to_bgr(pil, flags)
        return _np.ascontiguousarray(arr)
    except Exception:
        return None


def imread(filename, flags=IMREAD_COLOR):
    try:
        with open(filename, "rb") as f:
            return imdecode(_np.frombuffer(f.read(), dtype=_np.uint8), flags)
    except Exception:
        return None


def imencode(ext, img, params=None):
    try:
        arr = _to_ndarray(img)
        if arr.ndim == 3 and arr.shape[2] >= 3:
            rgb = arr[..., [2, 1, 0]]
        else:
            rgb = arr
        pil = _Image.fromarray(rgb)
        e = str(ext).lower()
        fmt = "JPEG" if e in ("jpg", "jpeg") else ("PNG" if e == "png" else "PNG")
        bio = _io.BytesIO()
        pil.save(bio, format=fmt)
        return True, _np.frombuffer(bio.getvalue(), dtype=_np.uint8).copy()
    except Exception:
        return False, _np.array([], dtype=_np.uint8)


# ---------------------------------------------------------------------------
# Drawing / GUI no-ops (useful on headless iOS)
# ---------------------------------------------------------------------------
def rectangle(img, pt1, pt2, color, thickness=1, lineType=8, shift=0):
    a = _to_ndarray(img)
    if a.ndim == 3:
        color = tuple(int(c) for c in (color if isinstance(color, (tuple, list)) else [color] * a.shape[2]))
    else:
        color = int(color[0] if isinstance(color, (tuple, list)) else color)
    x1, y1 = int(pt1[0]), int(pt1[1]); x2, y2 = int(pt2[0]), int(pt2[1])
    x1, x2 = min(x1, x2), max(x1, x2); y1, y2 = min(y1, y2), max(y1, y2)
    th = max(1, int(thickness))
    for t in range(th):
        if y1 + t <= y2:
            a[y1 + t:y1 + t + 1, x1:x2 + 1] = color
        if y2 - t >= y1:
            a[y2 - t:y2 - t + 1, x1:x2 + 1] = color
        if x1 + t <= x2:
            a[y1:y2 + 1, x1 + t:x1 + t + 1] = color
        if x2 - t >= x1:
            a[y1:y2 + 1, x2 - t:x2 - t + 1] = color
    return img


def imshow(winname, mat):
    return None


def waitKey(delay=0):
    return -1


def destroyAllWindows():
    return None


def getBuildInformation():
    return "cv2 iOS compatibility layer (NumPy/SciPy/Pillow)"


# A few generic helpers occasionally used by helper code
def transpose(src):
    return _np.ascontiguousarray(_to_ndarray(src).transpose(1, 0, 2) if _to_ndarray(src).ndim == 3 else _to_ndarray(src).T)


def flip(src, flipCode, dst=None):
    a = _to_ndarray(src)
    if flipCode == 0:
        return _np.ascontiguousarray(a[::-1])
    if flipCode == 1:
        return _np.ascontiguousarray(a[:, ::-1])
    if flipCode == -1:
        return _np.ascontiguousarray(a[::-1, ::-1])
    raise error("bad flipCode")


def normalize(src, dst=None, alpha=0, beta=1, norm_type=32, dtype=-1, mask=None):
    a = _to_ndarray(src).astype(_np.float64)
    mn, mx = float(a.min()), float(a.max())
    if mx - mn < 1e-12:
        out = _np.full_like(a, alpha, dtype=_np.float64)
    else:
        out = (a - mn) * (beta - alpha) / (mx - mn) + alpha
    if dtype == CV_8U or (dtype == -1 and _to_ndarray(src).dtype == _np.uint8):
        return _np.clip(_np.rint(out), 0, 255).astype(_np.uint8)
    if dtype == CV_32F or dtype == -1:
        return out.astype(_np.float32)
    return out.astype(_np.float64)


def convertScaleAbs(src, dst=None, alpha=1, beta=0):
    a = _to_ndarray(src).astype(_np.float64) * float(alpha) + float(beta)
    return _np.clip(_np.abs(a), 0, 255).astype(_np.uint8)


def warpAffine(src, M, dsize, dst=None, flags=INTER_LINEAR, borderMode=BORDER_CONSTANT, borderValue=0):
    img = _to_ndarray(src)
    h, w = img.shape[:2]
    nw, nh = (int(dsize[0]), int(dsize[1])) if not isinstance(dsize, int) else (int(dsize), int(img.shape[0]))
    M = _to_ndarray(M).astype(float)
    if M.shape == (2, 3):
        Minv = _np.linalg.inv(_np.vstack([M, [0, 0, 1]]))
    else:
        Minv = _np.linalg.inv(M)
    yy, xx = _np.meshgrid(_np.arange(nh, dtype=float), _np.arange(nw, dtype=float), indexing="ij")
    coords = _np.stack([xx.ravel(), yy.ravel(), _np.ones(xx.size)], axis=0)
    src_pts = Minv @ coords
    sx = (src_pts[0] / _np.where(_np.abs(src_pts[2]) < 1e-12, 1e-12, src_pts[2])).reshape(nh, nw)
    sy = (src_pts[1] / _np.where(_np.abs(src_pts[2]) < 1e-12, 1e-12, src_pts[2])).reshape(nh, nw)
    return _sample_bilinear(img, sx, sy, borderValue=borderValue)


def warpPerspective(src, M, dsize, dst=None, flags=INTER_LINEAR, borderMode=BORDER_CONSTANT, borderValue=0):
    return warpAffine(src, M, dsize, dst=dst, flags=flags, borderMode=borderMode, borderValue=borderValue)


def getPerspectiveTransform(src, dst):
    s = _to_ndarray(src).astype(float).reshape(-1, 2)
    d = _to_ndarray(dst).astype(float).reshape(-1, 2)
    A = []
    b = []
    for (x, y), (u, v) in zip(s, d):
        A.append([x, y, 1, 0, 0, 0, -u * x, -u * y]); b.append(u)
        A.append([0, 0, 0, x, y, 1, -v * x, -v * y]); b.append(v)
    h = _np.linalg.solve(_np.array(A, float), _np.array(b, float))
    return _np.append(h, 1.0).reshape(3, 3)


def getRotationMatrix2D(center, angle, scale):
    cx, cy = center
    rad = _math.radians(angle)
    alpha = _math.cos(rad) * scale
    beta = _math.sin(rad) * scale
    return _np.array([[alpha, beta, (1 - alpha) * cx - beta * cy],
                      [-beta, alpha, beta * cx + (1 - alpha) * cy]], dtype=_np.float64)


def perspectiveTransform(src, m):
    pts = _to_ndarray(src).astype(float)
    orig_shape = pts.shape
    p = pts.reshape(-1, 2)
    h = _np.concatenate([p, _np.ones((len(p), 1))], axis=1)
    M = _to_ndarray(m).astype(float).reshape(3, 3)
    q = (M @ h.T).T
    out = q[:, :2] / q[:, 2:3]
    return out.reshape(orig_shape)


def _sample_bilinear(img, sx, sy, borderValue=0):
    h, w = img.shape[:2]
    x0 = _np.floor(sx).astype(int); y0 = _np.floor(sy).astype(int)
    x1 = x0 + 1; y1 = y0 + 1
    fx = (sx - x0)[..., None] if img.ndim == 3 else (sx - x0)
    fy = (sy - y0)[..., None] if img.ndim == 3 else (sy - y0)
    def fetch(yy, xx):
        valid = (yy >= 0) & (yy < h) & (xx >= 0) & (xx < w)
        yy_c = _np.clip(yy, 0, h - 1); xx_c = _np.clip(xx, 0, w - 1)
        vals = img[yy_c, xx_c].astype(_np.float32)
        bv = borderValue
        if img.ndim == 3:
            if _np.isscalar(bv):
                bv = [bv] * img.shape[2]
            vals = _np.where(valid[..., None], vals, _np.array(bv, dtype=_np.float32))
        else:
            vals = _np.where(valid, vals, bv)
        return vals
    v00 = fetch(y0, x0); v01 = fetch(y0, x1); v10 = fetch(y1, x0); v11 = fetch(y1, x1)
    out = (v00 * (1 - fx) * (1 - fy) + v01 * fx * (1 - fy) + v10 * (1 - fx) * fy + v11 * fx * fy)
    return _round_clip(out, img.dtype) if _np.issubdtype(img.dtype, _np.integer) else out.astype(img.dtype)


def drawContours(image, contours, contourIdx, color, thickness=1, lineType=8, hierarchy=None, maxLevel=0, offset=(0, 0)):
    a = _to_ndarray(image)
    for c in (contours if contourIdx == -1 else [contours[contourIdx]]):
        pts = _to_ndarray(c).reshape(-1, 2).astype(int)
        for i in range(len(pts)):
            p0 = pts[i]; p1 = pts[(i + 1) % len(pts)]
            n = max(abs(p1[0] - p0[0]), abs(p1[1] - p0[1]), 1)
            xs = _np.rint(_np.linspace(p0[0], p1[0], n + 1)).astype(int)
            ys = _np.rint(_np.linspace(p0[1], p1[1], n + 1)).astype(int)
            ok = (xs >= 0) & (xs < a.shape[1]) & (ys >= 0) & (ys < a.shape[0])
            a[ys[ok], xs[ok]] = color
    return image



# ---------------------------------------------------------------------------
# Additions for RapidOCR (fillPoly/minAreaRect/boxPoints/mean/invert/etc.)
# ---------------------------------------------------------------------------
FONT_HERSHEY_SIMPLEX = 0
FONT_HERSHEY_PLAIN = 1
FONT_HERSHEY_DUPLEX = 2
FONT_HERSHEY_COMPLEX = 3
FONT_HERSHEY_TRIPLEX = 4
FONT_HERSHEY_COMPLEX_SMALL = 5
FONT_HERSHEY_SCRIPT_SIMPLEX = 6
FONT_HERSHEY_SCRIPT_COMPLEX = 7


def dilate(src, kernel, dst=None, anchor=None, iterations=1, borderType=BORDER_CONSTANT, borderValue=0):
    return _morph_op(src, MORPH_DILATE, kernel, iterations)


def erode(src, kernel, dst=None, anchor=None, iterations=1, borderType=BORDER_CONSTANT, borderValue=0):
    return _morph_op(src, MORPH_ERODE, kernel, iterations)


def mean(src, mask=None):
    a = _to_ndarray(src).astype(_np.float64)
    if mask is not None:
        m = _to_ndarray(mask)
        if m.ndim == a.ndim + 1:
            m = m[..., 0]
        sel = m > 0
        if not _np.any(sel):
            return (0.0, 0.0, 0.0, 0.0)
        if a.ndim == 2:
            vals = [float(a[sel].mean())]
        else:
            vals = [float(a[..., c][sel].mean()) for c in range(a.shape[2])]
    else:
        if a.ndim == 2:
            vals = [float(a.mean())]
        else:
            vals = [float(a[..., c].mean()) for c in range(a.shape[2])]
    vals = (vals + [0.0, 0.0, 0.0, 0.0])[:4]
    return tuple(vals)


def _as_poly_list(pts):
    p = _to_ndarray(pts)
    if isinstance(pts, (list, tuple)):
        # list of polygons or a single Nx2 array/list
        if len(pts) > 0 and isinstance(pts[0], (list, tuple, _np.ndarray)):
            arr0 = _np.asarray(pts[0])
            if arr0.ndim == 2 and arr0.shape[-1] == 2:
                return [ _np.asarray(x).reshape(-1, 2) for x in pts ]
    return [p.reshape(-1, 2)]


def fillPoly(img, pts, color, lineType=None, shift=0, offset=None):
    a = _to_ndarray(img)
    out = a.copy()
    from PIL import Image, ImageDraw
    if out.dtype != _np.uint8:
        work = _np.clip(out, 0, 255).astype(_np.uint8)
    else:
        work = out
    if work.ndim == 2:
        pil = Image.fromarray(work, mode='L')
    elif work.shape[2] == 3:
        pil = Image.fromarray(work, mode='RGB')
    elif work.shape[2] == 4:
        pil = Image.fromarray(work, mode='RGBA')
    else:
        raise error('fillPoly supports 1,3,4 channels')
    draw = ImageDraw.Draw(pil)
    if _np.isscalar(color):
        col = int(color)
        if pil.mode != 'L':
            col = (col,) * len(pil.getbands())
    else:
        cols = tuple(int(c) for c in _np.asarray(color).ravel())
        if pil.mode == 'L':
            col = cols[0]
        else:
            need = len(pil.getbands())
            if len(cols) == 1:
                col = cols * need
            elif len(cols) >= need:
                col = cols[:need]
            else:
                # OpenCV BGR/BGRA colour supplied for grayscale
                col = cols * need
    for poly in _as_poly_list(pts):
        xy = _np.rint(poly).astype(int)
        if offset is not None:
            xy = xy + _np.array(offset, dtype=int).reshape(1, 2)
        if len(xy) >= 3:
            draw.polygon([(int(x), int(y)) for x, y in xy], fill=col)
    res = _np.asarray(pil)
    if out.dtype != _np.uint8:
        res = res.astype(out.dtype)
    a[...] = res
    return img


def _convex_hull_float(points):
    pts = sorted(set((float(x), float(y)) for x, y in points))
    if len(pts) <= 1:
        return _np.array(pts, dtype=_np.float64)
    def cross(o, a, b):
        return (a[0]-o[0])*(b[1]-o[1]) - (a[1]-o[1])*(b[0]-o[0])
    lower = []
    for p in pts:
        while len(lower) >= 2 and cross(lower[-2], lower[-1], p) <= 0:
            lower.pop()
        lower.append(p)
    upper = []
    for p in reversed(pts):
        while len(upper) >= 2 and cross(upper[-2], upper[-1], p) <= 0:
            upper.pop()
        upper.append(p)
    return _np.array(lower[:-1] + upper[:-1], dtype=_np.float64)


def minAreaRect(points):
    pts = _to_ndarray(points).reshape(-1, 2).astype(_np.float64)
    if len(pts) == 0:
        return ((0.0, 0.0), (0.0, 0.0), 0.0)
    hull = _convex_hull_float(pts)
    if len(hull) == 1:
        return ((float(hull[0,0]), float(hull[0,1])), (0.0, 0.0), 0.0)
    if len(hull) == 2:
        dx, dy = hull[1] - hull[0]
        w = float(_np.hypot(dx, dy)); h = 0.0
        cx, cy = (hull[0] + hull[1]) / 2.0
        ang = float(_np.degrees(_np.arctan2(dy, dx)))
        if ang < -90: ang += 180
        if ang >= 90: ang -= 180
        return ((float(cx), float(cy)), (w, h), ang)
    best = None
    m = len(hull)
    for i in range(m):
        p0 = hull[i]; p1 = hull[(i+1) % m]
        ex, ey = p1 - p0
        L = _np.hypot(ex, ey)
        if L < 1e-12:
            continue
        ux, uy = ex / L, ey / L
        vx, vy = -uy, ux
        px = hull[:, 0] * ux + hull[:, 1] * uy
        py = hull[:, 0] * vx + hull[:, 1] * vy
        w = float(px.max() - px.min())
        h = float(py.max() - py.min())
        area = w * h
        if best is None or area < best[0] - 1e-9:
            cx_u = (px.max() + px.min()) / 2.0
            cy_v = (py.max() + py.min()) / 2.0
            cx = cx_u * ux + cy_v * vx
            cy = cx_u * uy + cy_v * vy
            ang = float(_np.degrees(_np.arctan2(uy, ux)))
            # opencv-style angle in (-90, 90]; width follows the edge direction
            while ang <= -90.0:
                ang += 180.0
            while ang > 90.0:
                ang -= 180.0
            best = (area, (float(cx), float(cy)), (w, h), ang)
    if best is None:
        return ((float(pts[:,0].mean()), float(pts[:,1].mean())), (0.0, 0.0), 0.0)
    return (best[1], best[2], best[3])


def boxPoints(box, out=None):
    (cx, cy), (w, h), angle = box
    a = _math.radians(float(angle))
    c = _math.cos(a); s = _math.sin(a)
    # OpenCV's RotatedRect points convention
    pts = _np.array([[-w/2.0, -h/2.0], [w/2.0, -h/2.0], [w/2.0, h/2.0], [-w/2.0, h/2.0]], dtype=_np.float64)
    x = pts[:, 0] * c - pts[:, 1] * s + float(cx)
    y = pts[:, 0] * s + pts[:, 1] * c + float(cy)
    out_arr = _np.stack([x, y], axis=1).astype(_np.float32)
    if out is not None:
        out_arr = out_arr.reshape(out.shape) if hasattr(out, 'shape') else out_arr
    return out_arr


def invert(src, dst=None):
    a = _to_ndarray(src).astype(_np.float64)
    if a.ndim == 2 and a.shape[0] == a.shape[1]:
        det = float(_np.linalg.det(a))
        if abs(det) < 1e-15:
            return (0.0, _np.zeros_like(a))
        inv = _np.linalg.inv(a)
        if a.shape[0] == 2 and a.shape[1] == 2:
            return (1.0, inv)
        return (float(_np.linalg.norm(a) * _np.linalg.norm(inv) + 1e-15), inv)
    if a.ndim == 2 and a.shape[0] == 3 and a.shape[1] == 3:
        det = float(_np.linalg.det(a))
        if abs(det) < 1e-15:
            return (0.0, _np.zeros_like(a))
        inv = _np.linalg.inv(a)
        return (float(_np.linalg.norm(a) * _np.linalg.norm(inv) + 1e-15), inv)
    raise error('invert only supports square matrices')


def polylines(img, pts, isClosed, color, thickness=1, lineType=8, shift=0):
    a = _to_ndarray(img)
    from PIL import Image, ImageDraw
    work = a if a.dtype == _np.uint8 else _np.clip(a, 0, 255).astype(_np.uint8)
    if work.ndim == 2:
        pil = Image.fromarray(work, mode='L')
    elif work.shape[2] == 3:
        pil = Image.fromarray(work, mode='RGB')
    elif work.shape[2] == 4:
        pil = Image.fromarray(work, mode='RGBA')
    else:
        raise error('polylines supports 1,3,4 channels')
    draw = ImageDraw.Draw(pil)
    if _np.isscalar(color):
        col = int(color)
        if pil.mode != 'L': col = (col,) * len(pil.getbands())
    else:
        cols = tuple(int(c) for c in _np.asarray(color).ravel())
        col = cols[0] if pil.mode == 'L' else (cols + (cols[-1],) * 4)[:len(pil.getbands())]
    for poly in _as_poly_list(pts):
        xy = _np.rint(poly).astype(int)
        seq = [(int(x), int(y)) for x, y in xy]
        if isClosed and len(seq) > 2:
            seq = seq + [seq[0]]
        if len(seq) >= 2:
            draw.line(seq, fill=col, width=max(1, int(thickness)))
    a[...] = _np.asarray(pil).astype(a.dtype)
    return img


def putText(img, text, org, fontFace=FONT_HERSHEY_SIMPLEX, fontScale=1.0, color=(255, 255, 255), thickness=1, lineType=8, bottomLeftOrigin=False):
    a = _to_ndarray(img)
    from PIL import Image, ImageDraw, ImageFont
    work = a if a.dtype == _np.uint8 else _np.clip(a, 0, 255).astype(_np.uint8)
    if work.ndim == 2:
        pil = Image.fromarray(work, mode='L')
    elif work.shape[2] == 3:
        pil = Image.fromarray(work, mode='RGB')
    elif work.shape[2] == 4:
        pil = Image.fromarray(work, mode='RGBA')
    else:
        raise error('putText supports 1,3,4 channels')
    draw = ImageDraw.Draw(pil)
    if _np.isscalar(color):
        col = int(color)
        if pil.mode != 'L': col = (col,) * len(pil.getbands())
    else:
        cols = tuple(int(c) for c in _np.asarray(color).ravel())
        col = cols[0] if pil.mode == 'L' else (cols + (cols[-1],) * 4)[:len(pil.getbands())]
    try:
        font = ImageFont.truetype('DejaVuSans.ttf', max(10, int(24 * float(fontScale))))
    except Exception:
        font = ImageFont.load_default()
    x, y = int(org[0]), int(org[1])
    if bottomLeftOrigin:
        y = pil.height - y
    draw.text((x, y), str(text), fill=col, font=font)
    a[...] = _np.asarray(pil).astype(a.dtype)
    return img


def imwrite(filename, img, params=None):
    from PIL import Image
    a = _to_ndarray(img)
    if a.dtype != _np.uint8:
        a = _np.clip(a, 0, 255).astype(_np.uint8)
    if a.ndim == 3 and a.shape[2] == 3:
        Image.fromarray(a, mode='RGB').save(filename)
    elif a.ndim == 2:
        Image.fromarray(a, mode='L').save(filename)
    elif a.ndim == 3 and a.shape[2] == 4:
        Image.fromarray(a, mode='RGBA').save(filename)
    else:
        raise error('imwrite supports 1,3,4 channels')
    return True


__all__ = [name for name in globals() if not name.startswith("_")]
