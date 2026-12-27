# -*- coding: utf-8 -*-
"""三月七小助手 iOS 内嵌 Python 桥（m7a_ios）。

由 Swift 侧通过 PyBridge 调用 `call(payload_json)`：
    payload = {"func": "<函数名>", "args": {...}}
返回 JSON 字符串：{"ok": bool, "result": ..., "stdout": "...", "stderr": "...", "error": "..."}

设计目标：
  * 只依赖 Python 标准库（iOS 上已内置 CPython 3.15 + numpy / scipy / requests）；
  * 能直接通过回环 HTTP + X-M7A-Token 控制同一进程内的 WKWebView 宿主；
  * 当随包的 March7thAssistant 源码可导入时，优先复用它的模块与任务目录。
"""

from __future__ import annotations

import os
import sys
import time


def _boot_trace(msg: str) -> None:
    """启动/崩溃排查：把每一步写到 Documents/m7a-launch.log（与 Swift 端同一文件）。"""
    try:
        home = os.environ.get("HOME") or os.path.expanduser("~")
        path = os.environ.get("M7A_TRACE_FILE") or os.path.join(home, "Documents", "m7a-launch.log")
        with open(path, "a", encoding="utf-8") as f:
            f.write(f"[python {time.strftime('%H:%M:%S')}] {msg}\n")
            f.flush()
    except Exception:
        pass


_boot_trace("m7a_ios.py top-level begin")
_boot_trace(f"python={sys.version.split()[0]} executable={sys.executable} argv0={sys.argv[:1]}")

import base64
import contextlib
import http.client
import io
import json
import os
import sys
import time
import traceback
from collections import deque

_boot_trace("stdlib imports complete")
APP_VERSION = "1.0.0-ios"
try:
    _SRC_DIR = os.path.dirname(os.path.abspath(__file__))
except NameError:
    # PyBridge 直接执行 bootstrap 文件时若没注入 __file__，退回当前工作目录（已 chdir 到 m7a-src）。
    _SRC_DIR = os.getcwd()

# --------------------------------------------------------------------------
# iOS 运行环境（必须在导入 March7thAssistant 任何模块前设置，config 单例会冻结路径）
# --------------------------------------------------------------------------
_HOME = os.environ.get("HOME") or os.path.expanduser("~")
if not _HOME or _HOME == "~":
    import tempfile
    _HOME = tempfile.gettempdir()
DATA_DIR = os.environ.get("M7A_DATA_DIR") or os.path.join(_HOME, "Documents", "m7a-data")
os.environ["M7A_DATA_DIR"] = DATA_DIR
_boot_trace(f"HOME={_HOME} DATA_DIR={DATA_DIR}")
try:
    os.makedirs(DATA_DIR, exist_ok=True)
except Exception as exc:
    _boot_trace(f"makedirs DATA_DIR failed: {exc}")
_ENV_DEFAULTS = {
    "MARCH7TH_DOCKER_STARTED": "true",
    "MARCH7TH_NON_INTERACTIVE": "1",
    "MARCH7TH_AFTER_FINISH": "None",
    "MARCH7TH_BROWSER_TYPE": "webkit",
    "MARCH7TH_CLOUD_GAME_ENABLE": "true",
    "MARCH7TH_BROWSER_HEADLESS_ENABLE": "true",
    "M7A_RUN_TRIGGER": "ai",
}
for _k, _v in _ENV_DEFAULTS.items():
    os.environ.setdefault(_k, _v)
for _pth in (os.path.join(_SRC_DIR, "_vendor"), _SRC_DIR):
    if os.path.isdir(_pth) and _pth not in sys.path:
        sys.path.insert(0, _pth)
try:
    os.chdir(_SRC_DIR)
except Exception as exc:
    _boot_trace(f"chdir failed: {exc}")
_boot_trace(f"env+sys.path ready: _SRC_DIR={_SRC_DIR} path0={sys.path[:4]}")
_boot_trace("import threading begin")

import threading
_boot_trace("import threading done")

_LOG_RING: "deque[dict]" = deque(maxlen=2000)
_LOG_SEQ = 0
_LOG_LOCK = threading.Lock()
_TEE_ACTIVE = False


def _trace(msg: str) -> None:
    _boot_trace(msg)


def _append_log(level: str, msg: str) -> dict:
    global _LOG_SEQ
    with _LOG_LOCK:
        _LOG_SEQ += 1
        entry = {"seq": _LOG_SEQ, "t": time.time(), "level": level, "msg": str(msg)}
        _LOG_RING.append(entry)
    return entry


def _log(level: str, msg: str) -> None:
    _append_log(level, msg)
    if not _TEE_ACTIVE:
        try:
            print(msg, flush=True)
        except Exception:
            pass


class _LineTee(io.TextIOBase):
    """把 print/日志实时写入日志环形缓冲（带行缓冲）。"""

    def __init__(self, level: str = "info"):
        self.level = level
        self._buf = ""
        self._lock = threading.Lock()

    def writable(self):
        return True

    def write(self, s):
        if not s:
            return 0
        text = s if isinstance(s, str) else str(s)
        with self._lock:
            self._buf += text.replace("\r\n", "\n").replace("\r", "\n")
            while "\n" in self._buf:
                line, self._buf = self._buf.split("\n", 1)
                if line.strip():
                    _append_log(self.level, line)
        return len(text)

    def flush(self):
        with self._lock:
            if self._buf.strip():
                _append_log(self.level, self._buf)
            self._buf = ""

    def isatty(self):
        return False


# --------------------------------------------------------------------------
# 回环 HTTP 控制客户端（与 module/game/cloud_webkit.WebKitHostClient 协议一致）
# --------------------------------------------------------------------------

def _raw_request(port: int, token: str, path: str, payload: dict | None = None, timeout: float = 15.0):
    body = json.dumps(payload or {}, ensure_ascii=False).encode("utf-8")
    headers = {
        "Host": f"127.0.0.1:{port}",
        "Content-Type": "application/json",
        "Content-Length": str(len(body)),
        "X-M7A-Token": str(token),
        "Connection": "close",
    }
    conn = http.client.HTTPConnection("127.0.0.1", int(port), timeout=timeout)
    try:
        conn.request("POST", path, body=body, headers=headers)
        resp = conn.getresponse()
        data = resp.read()
        rh = {k.lower(): v for k, v in resp.getheaders()}
        return resp.status, rh, data
    finally:
        conn.close()


def host_request(args: dict) -> dict:
    status, rh, data = _raw_request(int(args["port"]), args["token"], args.get("path", "/status"), args.get("payload") or {})
    ctype = rh.get("content-type", "")
    if "json" in ctype or data[:1] in (b"{", b"["):
        try:
            return {"status": status, "json": json.loads(data.decode("utf-8"))}
        except Exception:
            pass
    return {"status": status, "bytes": len(data), "headers": {k: rh[k] for k in ("content-type", "x-m7a-capture-ok") if k in rh}}


def host_status(args: dict) -> dict:
    status, _, data = _raw_request(int(args["port"]), args["token"], "/status", {})
    try:
        return {"status": status, "data": json.loads(data.decode("utf-8"))}
    except Exception:
        return {"status": status, "raw": data.decode("utf-8", "replace")[:1500]}


def host_eval(args: dict) -> dict:
    status, _, data = _raw_request(int(args["port"]), args["token"], "/eval", {"script": args.get("script", "null")}, timeout=float(args.get("timeout", 20)))
    try:
        return {"status": status, "data": json.loads(data.decode("utf-8"))}
    except Exception:
        return {"status": status, "raw": data.decode("utf-8", "replace")[:1500]}


def host_navigate(args: dict) -> dict:
    status, _, data = _raw_request(int(args["port"]), args["token"], "/navigate", {"url": args["url"]})
    try:
        return {"status": status, "data": json.loads(data.decode("utf-8"))}
    except Exception:
        return {"status": status, "raw": data.decode("utf-8", "replace")[:1000]}


# --------------------------------------------------------------------------
# 任务目录（与 module/task_catalog.py 的 TASKS 保持一致；导入失败时用内置静态表）
# --------------------------------------------------------------------------

_FALLBACK_TASKS = [
    {"id": "daily", "name": "每日实训", "subtitle": "完成当天的每日实训。", "group": "每天", "icon": "checklist"},
    {"id": "power", "name": "清体力", "subtitle": "按体力计划、培养目标、默认副本的顺序消耗开拓力。", "group": "每天", "icon": "bolt.fill"},
    {"id": "reward", "name": "领取奖励", "subtitle": "检查并领取已选的日常奖励。", "group": "每天", "icon": "gift.fill"},
    {"id": "activity", "name": "活动", "subtitle": "检查签到、双倍掉落和活动热点。", "group": "每天", "icon": "sparkles"},
    {"id": "fight", "name": "锄大地", "subtitle": "按地图路线清理大世界敌人。", "group": "每天", "icon": "map.fill"},
    {"id": "echo", "name": "历战余响", "subtitle": "按所选星期挑战历战余响。", "group": "每周", "icon": "crown.fill"},
    {"id": "currencywars", "name": "货币战争", "subtitle": "参加货币战争并获取每周积分。", "group": "每周", "icon": "medal.fill"},
    {"id": "universe", "name": "差分宇宙", "subtitle": "获取差分宇宙积分，或按配置运行模拟宇宙。", "group": "每周", "icon": "globe.asia.australia.fill"},
    {"id": "challenge", "name": "逐光捡金", "subtitle": "分别配置混沌回忆、虚构叙事和末日幻影。", "group": "每周", "icon": "trophy.fill"},
    {"id": "assets", "name": "资产管理", "subtitle": "处理每月兑换、光锥叠加和遗器清理。", "group": "按月和其他", "icon": "shippingbox.fill"},
]

_TASK_STEPS = {
    "daily": ["检查云游戏登录状态", "打开每日实训面板", "领取每日实训奖励"],
    "power": ["读取当前开拓力", "按配置选择副本并消耗开拓力"],
    "reward": ["检查支援/派遣/邮件/每日奖励", "领取可领取的奖励"],
    "activity": ["检查签到与活动页面", "领取活动奖励"],
    "fight": ["加载锄大地路线", "按路线清理敌人"],
    "echo": ["检查历战余响次数", "挑战历战余响"],
    "currencywars": ["进入货币战争", "获取每周积分"],
    "universe": ["进入差分宇宙", "完成本周积分"],
    "challenge": ["检查逐光捡金进度", "挑战已启用模式"],
    "assets": ["检查每月兑换", "处理光锥叠加与遗器清理"],
}


def _load_task_catalog():
    """尝试导入随包的 March7thAssistant 的 module.task_catalog；失败返回 None。"""
    _trace("_load_task_catalog begin")
    try:
        for pth in (os.path.join(_SRC_DIR, "_vendor"), _SRC_DIR):
            if os.path.isdir(pth) and pth not in sys.path:
                sys.path.insert(0, pth)
        try:
            os.chdir(_SRC_DIR)  # March7thAssistant 的 module.config 使用 ./assets/... 相对路径
        except Exception:
            pass
        _trace("import module.task_catalog begin")
        import module.task_catalog as tc  # type: ignore
        _trace("import module.task_catalog done")

        out = []
        group_map = {"每天": "每天", "每周": "每周", "按月和其他": "按月和其他", "限时": "限时", "常驻": "常驻"}
        for t in getattr(tc, "TASKS", ()):
            try:
                name = t.name
                group = t.group
                desc = t.description
            except Exception:
                continue
            out.append({"id": t.id, "name": name, "subtitle": desc, "group": group_map.get(group, group), "icon": ""})
        if out:
            _trace(f"_load_task_catalog done count={len(out)}")
            return out
    except Exception as exc:  # noqa: BLE001
        _trace(f"_load_task_catalog FAILED: {type(exc).__name__}: {exc}")
        _log("warning", f"task_catalog 导入失败（使用内置任务表）: {exc}")
    _trace("_load_task_catalog fallback to builtin")
    return None


def list_tasks(args: dict) -> list:
    cat = _load_task_catalog()
    return cat or _FALLBACK_TASKS


# --------------------------------------------------------------------------
# 任务执行（通过回环 HTTP 驱动 WKWebView 宿主）
# --------------------------------------------------------------------------

_ENTRY_STATE_SCRIPT = r"""
(function () {
  try {
    var b = window.__m7aWebKitBridge;
    var es = (b && typeof b.entryState === 'function') ? b.entryState() : null;
    return JSON.stringify({ title: document.title || '', url: String(location.href || ''), readyState: document.readyState, entry: es });
  } catch (e) { return JSON.stringify({ error: String(e) }); }
})()
"""


def _probe(port: int, token: str) -> dict:
    r = host_eval({"port": port, "token": token, "script": _ENTRY_STATE_SCRIPT})
    data = r.get("data") or {}
    res = data.get("result") if isinstance(data, dict) else None
    if isinstance(res, str):
        try:
            return json.loads(res)
        except Exception:
            return {"raw": res[:500]}
    return {"raw": str(data)[:500]}


_RUN_LOCK = threading.Lock()
_RUN_THREAD = None
_RUN_STATE = {
    "running": False,
    "current_task": None,
    "results": [],
    "ok": None,
    "error": None,
    "done_count": 0,
    "started_at": None,
    "finished_at": None,
    "tasks": [],
    "stop_requested": False,
}

# 任务 id -> 三月七小助手配置开关
_TASK_SWITCH_MAP = {
    "power": ("power_enable",),
    "daily": ("daily_enable",),
    "activity": ("activity_enable",),
    "reward": ("reward_enable",),
    "fight": ("fight_enable",),
    "echo": ("echo_of_war_enable",),
    "currencywars": ("currencywars_enable",),
    "universe": ("weekly_divergent_enable",),
    "challenge": ("forgottenhall_enable", "purefiction_enable", "apocalyptic_enable"),
    "assets": ("asset_manager_enable",),
}
_ALL_TASK_SWITCHES = sorted({sw for sws in _TASK_SWITCH_MAP.values() for sw in sws})

# 每个任务对应的 CLI 调用：None 表示走完整 main 流程（受配置开关控制）
_PAGE_TASKS = {"activity", "reward", "echo", "assets", "challenge"}
_ACTION_MAP = {
    "daily": "daily",
    "power": "power",
    "fight": "fight",
    "currencywars": "currencywars",
    "universe": "divergent",
}


def _sync_task_switches(selected_tasks, *, skip_echo=False):
    """把 App 中勾选的任务同步为 March7thAssistant 的配置开关并落盘。"""
    selected = set(selected_tasks)
    vals = {
        "control_backend": None,
        "cloud_game_enable": True,
        "cloud_game_fullscreen_enable": False,
        "browser_type": "webkit",
        "browser_headless_enable": True,
        "ui_profile": "pc_1080",
        "after_finish": "None",
        "auto_update": False,
    }
    for tid, switches in _TASK_SWITCH_MAP.items():
        enabled = tid in selected
        if tid == "echo" and skip_echo:
            enabled = False
        for sw in switches:
            vals[sw] = enabled
    if "challenge" in selected:
        for sw in _TASK_SWITCH_MAP["challenge"]:
            vals[sw] = True
    if "assets" in selected:
        # App 没有二级开关：启用资产管理时同时启用常见的每月兑换/光锥叠加/遗器清理子项
        vals.update({
            "asset_manager_enable": True,
            "asset_self_molding_resin_enable": True,
            "asset_lc3_star_superimpose_enable": True,
            "break_down_level_four_relicset": True,
            "asset_ember_special_pass_enable": True,
        })
    import module.config as config_mod
    cfg = config_mod.cfg
    try:
        cfg.set_values(vals)
    except Exception as exc:  # noqa: BLE001
        _log("warning", f"同步任务开关失败（继续运行）: {exc}")


def _run_main_invocation(argv_extra, stdout_proxy, stderr_proxy):
    """在当前 Python 进程中执行一次 main.py，返回 (exit_code, detail)。"""
    import runpy

    main_py = os.path.join(_SRC_DIR, "main.py")
    if not os.path.isfile(main_py):
        return 127, f"缺少 main.py: {main_py}"
    old_argv = sys.argv[:]
    try:
        sys.argv = ["main.py", "--non-interactive", "--data-dir", DATA_DIR, *argv_extra]
        with contextlib.redirect_stdout(stdout_proxy), contextlib.redirect_stderr(stderr_proxy):
            try:
                runpy.run_path(main_py, run_name="__main__")
                return 0, ""
            except SystemExit as se:
                code = se.code
                if code is None:
                    code = 0
                elif not isinstance(code, int):
                    print(str(code), flush=True)
                    code = 0 if not str(code) else 1
                return int(code), ""
    except BaseException as exc:  # noqa: BLE001
        traceback.print_exc()
        return 1, f"{type(exc).__name__}: {exc}"
    finally:
        sys.argv = old_argv


def _task_invocations(tasks):
    """把 App 任务列表映射为一次或两次 main.py 调用。

    同一次运行中共享一个云游戏会话（避免每个任务都重新开关云游戏）：
      * 常规任务由完整 main 流程按配置开关执行；
      * 仅当只选了「历战余响」而未选「清体力」时，用 routine --page-task echo 单独执行
        （完整流程里历战余响依赖清体力开关，单独启用它会误触发清体力）。
    """
    selected = set(tasks)
    main_tasks = [t for t in tasks if not (t == "echo" and "power" not in selected)]
    groups = []
    if main_tasks:
        groups.append((main_tasks, []))
    if "echo" in selected and "power" not in selected:
        groups.append((["echo"], ["routine", "--page-task", "echo"]))
    return groups


def _run_worker(tasks, port, token, skip_echo):
    _trace(f"_run_worker start tasks={tasks} skip_echo={skip_echo}")
    global _TEE_ACTIVE
    out_tee = _LineTee("info")
    err_tee = _LineTee("error")
    try:
        os.environ["M7A_HOST_PORT"] = str(port)
        os.environ["M7A_HOST_TOKEN"] = str(token)
        os.chdir(_SRC_DIR)
        _log("info", f"════ 三月七小助手 iOS 任务开始（{len(tasks)} 项）════")
        _sync_task_switches(tasks, skip_echo=skip_echo)
        groups = _task_invocations(tasks)
        results = []
        all_ok = True
        for group_tasks, argv_extra in groups:
            if _RUN_STATE.get("stop_requested"):
                for tid in group_tasks:
                    results.append({"task_id": tid, "ok": False, "error": "用户停止"})
                all_ok = False
                break
            label = "全部任务" if not argv_extra else "历战余响"
            _RUN_STATE["current_task"] = label
            _log("info", f"▶ 开始执行：{'、'.join(group_tasks)}")
            _TEE_ACTIVE = True
            try:
                code, detail = _run_main_invocation(argv_extra, out_tee, err_tee)
            finally:
                _TEE_ACTIVE = False
                out_tee.flush()
                err_tee.flush()
            ok = code == 0
            if not ok:
                all_ok = False
                _log("error", f"✘ 执行失败（退出码 {code}）{detail}")
            else:
                _log("success", "✔ 执行完成")
            for tid in group_tasks:
                results.append({"task_id": tid, "ok": ok, "exit_code": code})
            _RUN_STATE["done_count"] = len(results)
            _RUN_STATE["results"] = list(results)
        _RUN_STATE["results"] = results
        _RUN_STATE["ok"] = bool(all_ok and results)
        _RUN_STATE["error"] = None if all_ok else "任务未全部成功，请查看日志"
        _log("success" if _RUN_STATE["ok"] else "error", "════ 本次运行结束 ════")
    except BaseException as exc:  # noqa: BLE001
        _log("error", f"任务执行异常: {type(exc).__name__}: {exc}")
        traceback.print_exc()
        _RUN_STATE["ok"] = False
        _RUN_STATE["error"] = f"{type(exc).__name__}: {exc}"
    finally:
        _RUN_STATE["finished_at"] = time.time()
        _RUN_STATE["running"] = False
        _RUN_STATE["current_task"] = None


def _start_tasks(tasks, port, token):
    global _RUN_THREAD
    with _RUN_LOCK:
        if _RUN_STATE.get("running"):
            return {"ok": True, "async": True, "busy": True, "task_ids": _RUN_STATE.get("tasks", [])}
        tasks = [str(t) for t in (tasks or []) if str(t) in _TASK_SWITCH_MAP]
        if not tasks:
            tasks = ["daily"]
        if not port:
            raise RuntimeError("宿主端口未就绪")
        skip_echo = ("echo" in tasks and "power" not in tasks)
        _RUN_STATE.update({
            "running": True,
            "current_task": "全部任务" if len(tasks) > 1 else tasks[0],
            "results": [],
            "ok": None,
            "error": None,
            "done_count": 0,
            "started_at": time.time(),
            "finished_at": None,
            "tasks": list(tasks),
            "stop_requested": False,
        })
        _RUN_THREAD = threading.Thread(
            target=_run_worker,
            args=(list(tasks), int(port), str(token), skip_echo),
            name="M7ATaskWorker",
            daemon=True,
        )
        _RUN_THREAD.start()
        return {"ok": True, "async": True, "task_ids": list(tasks)}


def run_task(args: dict) -> dict:
    """兼容旧接口：异步启动单个任务。"""
    tid = str(args.get("task_id", "daily"))
    return _start_tasks([tid], int(args.get("port", 0)), str(args.get("token", "")))


def run_tasks(args: dict) -> dict:
    _trace(f"run_tasks enter tasks={args.get('tasks')}")
    """异步启动一批任务（同一云游戏会话内完成），Swift 侧通过 run_status 轮询。"""
    tasks = args.get("tasks") or ["daily"]
    return _start_tasks(tasks, int(args.get("port", 0)), str(args.get("token", "")))


def run_status(args: dict) -> dict:
    """返回后台任务状态与 since 之后的新日志。"""
    since = 0
    try:
        since = int(args.get("since", 0) or 0)
    except Exception:
        since = 0
    with _LOG_LOCK:
        logs = [dict(it) for it in _LOG_RING if int(it.get("seq", 0)) > since]
    st = dict(_RUN_STATE)
    st.pop("stop_requested", None)
    st["logs"] = logs
    return st


def stop_tasks(args: dict) -> dict:
    """请求停止当前运行（写入 main.py 的 PauseController 控制文件）。"""
    _RUN_STATE["stop_requested"] = True
    path = os.environ.get("MARCH7TH_CONTROL_FILE")
    if not path:
        return {"ok": False, "error": "控制文件尚未就绪"}
    try:
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump({"command": "stop"}, f)
        os.replace(tmp, path)
        _log("warning", "已发送停止指令")
        return {"ok": True}
    except Exception as exc:  # noqa: BLE001
        return {"ok": False, "error": str(exc)}


def get_logs(args: dict) -> list:
    try:
        since = int(args.get("since", 0) or 0)
    except Exception:
        since = 0
    return [dict(it) for it in list(_LOG_RING) if int(it.get("seq", 0)) > since]


def clear_logs(args: dict) -> bool:
    _LOG_RING.clear()
    return True


# --------------------------------------------------------------------------
# 启动自检
# --------------------------------------------------------------------------

_CAP_CANDIDATES = [
    "numpy", "scipy", "requests", "urllib3", "certifi",
    "module", "module.task_catalog", "module.game.cloud_webkit", "module.config",
    "tasks", "utils.paths", "PIL", "cv2", "rapidocr", "ruamel.yaml", "psutil",
]


def bootstrap(args: dict) -> dict:
    _trace("bootstrap begin")
    caps = []
    for name in _CAP_CANDIDATES:
        _trace(f"bootstrap import begin: {name}")
        try:
            __import__(name)
            _trace(f"bootstrap import ok: {name}")
            caps.append({"name": name, "ok": True})
        except Exception as exc:  # noqa: BLE001
            _trace(f"bootstrap import FAIL: {name}: {type(exc).__name__}: {exc}")
            caps.append({"name": name, "ok": False, "error": f"{type(exc).__name__}: {exc}"})
    _trace("bootstrap list_tasks begin")
    result = {
        "python": sys.version.split()[0],
        "version": sys.version,
        "executable": sys.executable,
        "prefix": sys.prefix,
        "path": list(sys.path),
        "src_dir": _SRC_DIR,
        "app_version": APP_VERSION,
        "capabilities": caps,
        "task_count": len(list_tasks({})),
    }
    _trace("bootstrap complete")
    return result


FUNCS = {
    "bootstrap": bootstrap,
    "list_tasks": list_tasks,
    "host_status": host_status,
    "host_request": host_request,
    "host_eval": host_eval,
    "host_navigate": host_navigate,
    "run_task": run_task,
    "run_tasks": run_tasks,
    "run_status": run_status,
    "stop_tasks": stop_tasks,
    "get_logs": get_logs,
    "clear_logs": clear_logs,
}


_boot_trace("m7a_ios.py top-level complete (FUNCS ready)")


def call(payload_json: str) -> str:
    _trace(f"call enter payload_len={len(payload_json or '')}")
    try:
        payload = json.loads(payload_json or "{}")
    except Exception as exc:  # noqa: BLE001
        return json.dumps({"ok": False, "error": f"bad payload: {exc}"}, ensure_ascii=False)
    func = payload.get("func", "")
    args = payload.get("args") or {}
    if isinstance(args, str):
        try:
            args = json.loads(args)
        except Exception:
            args = {}
    out, err = io.StringIO(), io.StringIO()
    try:
        fn = FUNCS.get(func)
        if fn is None:
            raise KeyError(f"unknown function: {func}")
        if not (func in ("run_status", "get_logs") and len(_LOG_RING) > 0):
            _trace(f"call dispatch func={func}")
        if func in ("run_status", "get_logs", "stop_tasks"):
            # 轮询/控制接口不接管全局 sys.stdout，避免打断后台 worker 的实时日志输出
            result = fn(args)
            if func == "stop_tasks":
                _trace(f"call return func={func}")
            return json.dumps({"ok": True, "result": result, "stdout": "", "stderr": ""}, ensure_ascii=False)
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            result = fn(args)
        _trace(f"call return ok func={func}")
        return json.dumps({"ok": True, "result": result, "stdout": out.getvalue(), "stderr": err.getvalue()}, ensure_ascii=False)
    except BaseException:  # noqa: BLE001
        _trace(f"call EXCEPTION func={func}: {traceback.format_exc()[:1500]}")
        return json.dumps({
            "ok": False,
            "error": traceback.format_exc(),
            "stdout": out.getvalue(),
            "stderr": err.getvalue(),
        }, ensure_ascii=False)
