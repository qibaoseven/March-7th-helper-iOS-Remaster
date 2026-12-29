"""Host-side Core AI / Core ML screen classifier client (Python side)."""
from __future__ import annotations

import base64
import http.client
import io
import json
import os
import threading
import time

_LOCK = threading.Lock()
_STATE = {"available": None, "info": {}, "last_probe": 0.0}


def _env():
    if os.environ.get("M7A_AI_NATIVE", "1") == "0":
        return None
    port = os.environ.get("M7A_HOST_PORT")
    token = os.environ.get("M7A_HOST_TOKEN")
    if not port or not token:
        return None
    try:
        return int(port), str(token)
    except Exception:
        return None


def _http(path, payload, timeout=10.0):
    env = _env()
    if env is None:
        return None
    port, token = env
    body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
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
        try:
            obj = json.loads(data.decode("utf-8"))
        except Exception:
            obj = {"ok": False, "error": data[:200].decode("utf-8", "replace")}
        return resp.status, obj
    finally:
        conn.close()


def status(force=False):
    if _env() is None:
        return {"available": False, "error": "disabled_or_no_host"}
    now = time.monotonic()
    with _LOCK:
        if not force and _STATE["available"] is not None and now - _STATE["last_probe"] < 30.0:
            return dict(_STATE["info"], available=bool(_STATE["available"]))
        _STATE["last_probe"] = now
    try:
        res = _http("/ai/status", {}, timeout=3.0)
        obj = res[1] if res else {}
    except Exception as exc:
        obj = {"ok": False, "available": False, "error": str(exc)}
    with _LOCK:
        _STATE["available"] = bool(obj.get("available"))
        _STATE["info"] = obj
    return obj


def available():
    obj = status()
    return bool(obj.get("available"))


def classify(image):
    """Classify a PIL Image or JPEG bytes; returns host JSON or None."""
    if not available():
        return None
    try:
        if isinstance(image, (bytes, bytearray)):
            raw = bytes(image)
        else:
            from PIL import Image
            im = image.convert("RGB") if getattr(image, "mode", "RGB") != "RGB" else image
            buf = io.BytesIO()
            im.save(buf, format="JPEG", quality=92, subsampling=0)
            raw = buf.getvalue()
        b64 = base64.b64encode(raw).decode("ascii")
        res = _http("/ai/classify", {"image_base64": b64}, timeout=12.0)
        if res is None:
            return None
        code, obj = res
        if code != 200 or not obj.get("ok"):
            return {"ok": False, "error": obj.get("error", "http_%s" % code), "backend": obj.get("backend", "none")}
        return obj
    except Exception as exc:
        return {"ok": False, "error": str(exc)}
