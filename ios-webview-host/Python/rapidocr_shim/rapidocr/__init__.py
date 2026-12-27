"""iOS 版 rapidocr 兼容层。

把 RapidOCR 的调用转发到 App 内置 WKWebView 宿主控制服务（Swift Vision OCR）。
只依赖 Python 标准库 + Pillow/numpy，供 March7thAssistant 原样导入使用。
"""
from __future__ import annotations

import base64
import io
import json
import os

import http.client


class EngineType:
    ONNXRUNTIME = "onnxruntime"
    OPENVINO = "openvino"


class LangDet:
    CH = "ch"
    EN = "en"


class OCRVersion:
    PPOCRV4 = "PP-OCRv4"
    PPOCRV3 = "PP-OCRv3"


class ModelType:
    MOBILE = "mobile"
    SERVER = "server"


class RapidOCROutput:
    def __init__(self, items=None):
        self.items = list(items or [])
        self.boxes = [it["box"] for it in self.items] or None
        self.txts = [it["txt"] for it in self.items] or None
        self.scores = [it["score"] for it in self.items] or None

    def to_json(self):
        return [
            {"box": it["box"], "txt": it["txt"], "score": float(it["score"])}
            for it in self.items
        ]


def _host_request(path, payload, timeout=60.0):
    port = int(os.environ.get("M7A_HOST_PORT", "0") or "0")
    token = os.environ.get("M7A_HOST_TOKEN", "")
    if port <= 0:
        raise RuntimeError("M7A_HOST_PORT 未设置，无法调用宿主 OCR 服务")
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        conn.request(
            "POST",
            path,
            body=body,
            headers={
                "Content-Type": "application/json",
                "Content-Length": str(len(body)),
                "X-M7A-Token": token,
            },
        )
        resp = conn.getresponse()
        raw = resp.read()
        if resp.status != 200:
            raise RuntimeError(f"宿主 {path} 返回 HTTP {resp.status}: {raw[:200]!r}")
        return json.loads(raw.decode("utf-8"))
    finally:
        conn.close()


class RapidOCR:
    def __init__(self, params=None):
        self.params = dict(params or {})
        score = 0.5
        for key in ("Global.text_score", "text_score"):
            if key in self.params:
                try:
                    score = float(self.params[key])
                except Exception:
                    pass
        self.text_score = score
        self._closed = False

    # 与真实 RapidOCR 一致的接口：返回 RGB ndarray
    def load_img(self, img):
        import numpy as np
        from PIL import Image

        if isinstance(img, np.ndarray):
            arr = img
            if arr.ndim == 2:
                arr = np.stack([arr] * 3, axis=-1)
            elif arr.shape[-1] == 4:
                arr = arr[..., :3]
            return np.ascontiguousarray(arr)
        if isinstance(img, Image.Image):
            return np.asarray(img.convert("RGB"))
        if isinstance(img, (str, os.PathLike)):
            return np.asarray(Image.open(os.fspath(img)).convert("RGB"))
        arr = np.asarray(img)
        if arr.ndim == 2:
            arr = np.stack([arr] * 3, axis=-1)
        return np.ascontiguousarray(arr[..., :3])

    def _to_image_bytes(self, img):
        import numpy as np
        from PIL import Image

        if isinstance(img, Image.Image):
            im = img.convert("RGB")
        else:
            arr = self.load_img(img)
            im = Image.fromarray(arr)
        buf = io.BytesIO()
        try:
            im.save(buf, format="JPEG", quality=90)
        except Exception:
            buf = io.BytesIO()
            im.save(buf, format="PNG")
        return buf.getvalue()

    def _run_image(self, img):
        image_bytes = self._to_image_bytes(img)
        payload = {
            "image_base64": base64.b64encode(image_bytes).decode("ascii"),
            "languages": ["zh-Hans", "en-US"],
        }
        data = _host_request("/ocr", payload)
        if not data.get("ok"):
            raise RuntimeError(f"Vision OCR 失败: {data.get('error')}")
        out = []
        for item in data.get("results") or []:
            txt = str(item.get("txt") or "")
            if not txt.strip():
                continue
            score = float(item.get("score") or 0.0)
            box = item.get("box") or [[0, 0], [0, 0], [0, 0], [0, 0]]
            try:
                box = [[float(p[0]), float(p[1])] for p in box]
            except Exception:
                continue
            out.append({"box": box, "txt": txt, "score": score})
        return out

    def __call__(self, img, use_det=None, use_cls=None, use_rec=None):
        return RapidOCROutput(self._run_image(img))

    def recognize_txt(self, imgs):
        items = []
        for img in imgs or []:
            res = self._run_image(img)
            if not res:
                continue
            txt = "".join(it["txt"] for it in res)
            score = min(it["score"] for it in res)
            box = res[0]["box"]
            items.append({"box": box, "txt": txt, "score": score})
        return RapidOCROutput(items)

    def close(self):
        self._closed = True

    def __del__(self):
        try:
            self._closed = True
        except Exception:
            pass


__all__ = [
    "EngineType",
    "LangDet",
    "OCRVersion",
    "ModelType",
    "RapidOCROutput",
    "RapidOCR",
]
