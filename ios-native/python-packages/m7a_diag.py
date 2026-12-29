"""Rolling match diagnostics: recent hit window, highest score, screenshot."""
from __future__ import annotations

import base64
import http.client
import io
import json
import os
import threading
import time

_LOCK = threading.Lock()
_LAST_FRAME_AT = 0.0
_LAST_SENT = None


def _env():
    port = os.environ.get("M7A_HOST_PORT")
    token = os.environ.get("M7A_HOST_TOKEN")
    if not port or not token:
        return None
    try:
        return int(port), str(token)
    except Exception:
        return None


def _http(path, payload, timeout=6.0):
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
            return resp.status, json.loads(data.decode("utf-8"))
        except Exception:
            return resp.status, {"ok": False, "error": data[:200].decode("utf-8", "replace")}
    finally:
        conn.close()


def record(backend, screen_id, score, threshold, matched, frame=None, top=None, note=""):
    """Send one screen-probe result to the host (best-effort, never raises)."""
    global _LAST_FRAME_AT, _LAST_SENT
    try:
        payload = {
            "backend": str(backend),
            "screen_id": str(screen_id or "none"),
            "score": float(score or 0.0),
            "threshold": float(threshold or 0.0),
            "matched": bool(matched),
            "note": str(note or ""),
        }
        if top:
            parts = []
            for item in top[:4]:
                if isinstance(item, dict):
                    parts.append("%s:%.3f" % (item.get("id", "?"), float(item.get("score", 0.0))))
                else:
                    parts.append("%s:%.3f" % (item[0], float(item[1])))
            payload["top"] = ", ".join(parts)
        now = time.monotonic()
        include_frame = frame is not None and (matched or (now - _LAST_FRAME_AT) >= 1.5)
        if include_frame:
            try:
                from PIL import Image
                im = frame.convert("RGB") if getattr(frame, "mode", "RGB") != "RGB" else frame
                buf = io.BytesIO()
                im.save(buf, format="JPEG", quality=80, subsampling=2)
                payload["frame_base64"] = base64.b64encode(buf.getvalue()).decode("ascii")
                _LAST_FRAME_AT = now
            except Exception:
                pass
        res = _http("/diag/match", payload)
        if res is not None:
            _LAST_SENT = res[1]
        return res[1] if res else None
    except Exception:
        return None


def status():
    try:
        res = _http("/diag/status", {}, timeout=3.0)
        return res[1] if res else None
    except Exception:
        return None
