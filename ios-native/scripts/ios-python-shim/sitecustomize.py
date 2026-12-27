"""Target-Python shim for cross-building Python packages for iOS arm64.

Activated only when IOS_TARGET_PYTHON=1 is set by scripts/ios-python.
Makes the host CPython 3.15.2 report the sysconfig/platform of our iOS
CPython 3.15.2 build under dist/python.
"""
import os, sys, sysconfig, platform, importlib.machinery

if os.environ.get("IOS_TARGET_PYTHON") != "1":
    raise ImportError("ios-python shim active without IOS_TARGET_PYTHON=1")

_HERE = os.path.dirname(os.path.abspath(__file__))
_TARGET = os.path.abspath(os.path.join(_HERE, "..", "..", "dist", "python"))
_TARGET_STDLIB = os.path.join(_TARGET, "lib", "python3.15")
_PLATFORM = "ios-17.0-arm64-iphoneos"
_SUFFIX = ".cpython-315-iphoneos.so"

# Load the target build-time sysconfig dictionary.
_ns = {}
with open(os.path.join(_TARGET_STDLIB, "_sysconfigdata__ios_arm64-iphoneos.py"), encoding="utf-8") as f:
    exec(compile(f.read(), "_sysconfigdata__ios_arm64-iphoneos.py", "exec"), _ns)
_tv = dict(_ns["build_time_vars"])

def _paths(relative=False):
    # With vars={"base": "", "platbase": ""} sysconfig paths must keep their
    # leading "/" (e.g. "/lib/python3.15/site-packages"); Meson strips it.
    base = "/" if relative else _TARGET
    def P(rel):
        return os.path.join(base, rel) if base else rel
    return {
        "stdlib": P("lib/python3.15"),
        "platstdlib": P("lib/python3.15"),
        "purelib": P("lib/python3.15/site-packages"),
        "platlib": P("lib/python3.15/site-packages"),
        "include": P("include/python3.15"),
        "platinclude": P("include/python3.15"),
        "scripts": P("bin"),
        "data": P("."),
    }

_abs_paths = _paths(False)
_rel_paths = _paths(True)

_tv.update({
    "prefix": _TARGET,
    "exec_prefix": _TARGET,
    "base": _TARGET,
    "platbase": _TARGET,
    "installed_base": _TARGET,
    "installed_platbase": _TARGET,
    "INCLUDEPY": _abs_paths["include"],
    "CONFINCLUDEPY": _abs_paths["include"],
    "BINLIBDEST": _abs_paths["stdlib"],
    "LIBDIR": os.path.join(_TARGET, "lib"),
    "BINDIR": _abs_paths["scripts"],
    "DESTSHARED": os.path.join(_abs_paths["stdlib"], "lib-dynload"),
    "EXT_SUFFIX": _SUFFIX,
    "SOABI": "cpython-315-iphoneos",
    "MULTIARCH": "arm64-iphoneos",
    "MACHDEP": "ios",
    "PYTHONFRAMEWORKPREFIX": _TARGET,
    "PYTHONFRAMEWORK": "Python",
    "CC": os.path.join(_HERE, "..", "..", "toolchain", "ios-clang24"),
    "CXX": os.path.join(_HERE, "..", "..", "toolchain", "ios-clang++24"),
})

def _get_config_vars(*args):
    if not args:
        return dict(_tv)
    out = []
    for a in args:
        if isinstance(a, str):
            out.append(_tv.get(a))
        else:
            raise TypeError("get_config_vars arguments must be strings")
    return out if len(args) > 1 else out[0]

def _get_config_var(name):
    return _tv.get(name)

def _get_paths(scheme=None, vars=None, expand=True):
    if vars:
        # sysconfig passes {'base': '', 'platbase': '', 'installed_base': ''}
        return dict(_rel_paths)
    return dict(_abs_paths)

def _get_path(name, scheme=None, vars=None, expand=True):
    return _get_paths(scheme=scheme, vars=vars, expand=expand)[name]

sysconfig.get_config_vars = _get_config_vars
sysconfig.get_config_var = _get_config_var
sysconfig.get_paths = _get_paths
sysconfig.get_path = _get_path
sysconfig.get_platform = lambda: _PLATFORM
sysconfig.get_python_version = lambda: "3.15"
sysconfig.get_default_scheme = lambda: "posix_prefix"
sysconfig.get_preferred_scheme = lambda key: "posix_prefix"

platform.machine = lambda: "arm64"
platform.system = lambda: "iOS"
platform.release = lambda: "17.0"
def _ios_ver(system="", release="", major=0, minor=0, patch=0, is_simulator=False):
    return __import__("collections").namedtuple("ios_ver", "system release major minor patch is_simulator")(
        "iOS", "17.0", 17, 0, 0, False)
platform.ios_ver = _ios_ver

# Make target interpreter identity visible to build scripts.
sys.platform = "ios"
sys.prefix = sys.base_prefix = sys.exec_prefix = sys.base_exec_prefix = _TARGET
if _TARGET_STDLIB not in sys.path:
    sys.path.append(_TARGET_STDLIB)
try:
    sys.implementation._multiarch = "arm64-iphoneos"
except Exception:
    pass
importlib.machinery.EXTENSION_SUFFIXES = [_SUFFIX, ".abi3.so", ".so"]
