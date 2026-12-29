#!/usr/bin/env bash
# 为 iOS 完整版 App 准备运行时输入（在 CI 上执行；生成物体积大且不入 git）：
#   ios-webview-host/Vendor/python/{include,lib}      CPython 头文件与 libpython3.15.a
#   ios-webview-host/Resources/python-runtime/        CPython 标准库 + site-packages
#   ios-webview-host/Resources/m7a-src/               March7thAssistant 源码 + m7a_ios.py
set -euo pipefail

ROOT="${GITHUB_WORKSPACE:-$(cd "$(dirname "$0")/.." && pwd)}"
APP="$ROOT/ios-webview-host"
PY_TGZ="$ROOT/ci-inputs/dist-python.tar.gz"
M7A_REPO="${M7A_REPO:-https://github.com/moesnow/March7thAssistant}"
M7A_REF="${M7A_REF:-3c8cea78b1f6943470c5c874d0a1553f1d4b5860}"

echo "[prepare] app=$APP"
rm -rf "$APP/Vendor/python" "$APP/Resources/python-runtime" "$APP/Resources/m7a-src"
mkdir -p "$APP/Vendor/python" "$APP/Resources/python-runtime/lib" "$APP/Resources/m7a-src"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "[prepare] extracting dist-python.tar.gz ($(du -h "$PY_TGZ" | cut -f1))"
tar -xzf "$PY_TGZ" -C "$WORK"
PYDIST="$(find "$WORK" -maxdepth 5 -type d -path '*/dist/python' | head -n1 || true)"
if [ -z "$PYDIST" ]; then
  echo "[prepare] ERROR: dist/python not found in tarball"; find "$WORK" -maxdepth 4 | head -40; exit 1
fi
cp -R "$PYDIST/include" "$APP/Vendor/python/include"
mkdir -p "$APP/Vendor/python/lib"
cp "$PYDIST/lib/libpython3.15.a" "$APP/Vendor/python/lib/"
cp -R "$PYDIST/lib/python3.15" "$APP/Resources/python-runtime/lib/python3.15"
# 动态 Python.framework：dist-python 内所有扩展 .so 均链接 @rpath/Python.framework/Python（MH_DYLIB）
mkdir -p "$APP/Vendor/python/Python.framework"
cp "$PYDIST/Python.framework/Python" "$APP/Vendor/python/Python.framework/Python"
if [ -f "$PYDIST/Python.framework/Info.plist" ]; then
  cp "$PYDIST/Python.framework/Info.plist" "$APP/Vendor/python/Python.framework/Info.plist"
else
  cat > "$APP/Vendor/python/Python.framework/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleExecutable</key><string>Python</string>
<key>CFBundleIdentifier</key><string>top.m7a.Python</string>
<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
<key>CFBundleName</key><string>Python</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleShortVersionString</key><string>3.15</string>
<key>CFBundleVersion</key><string>3.15.2</string>
<key>MinimumOSVersion</key><string>17.0</string>
</dict></plist>
PLIST
fi
du -sh "$APP/Vendor/python" "$APP/Resources/python-runtime"

# 拉取协作者/CI 已构建好的原生扩展包（Pillow / SciPy），放入 site-packages
SITE="$APP/Resources/python-runtime/lib/python3.15/site-packages"
fetch_ci_file() {
  local branch="$1" file="$2" out="$3"
  git -C "$ROOT" fetch -q --depth 1 origin "refs/heads/$branch:refs/remotes/origin/$branch" 2>/dev/null || return 1
  git -C "$ROOT" show "origin/$branch:$file" > "$out" 2>/dev/null || return 1
  [ -s "$out" ]
}
# OpenCV iOS 静态 framework（由 build-opencv-ios.yml 生成并推到 ci-output-opencv-ios 分支）
if [ -d "$APP/Vendor/opencv/opencv2.framework" ]; then
  echo "[prepare] using cached OpenCV framework at Vendor/opencv"
elif fetch_ci_file ci-output-opencv-ios opencv2.framework.zip "$WORK/opencv2.framework.zip"; then
  echo "[prepare] installing OpenCV framework from ci-output-opencv-ios ($(du -h "$WORK/opencv2.framework.zip" | cut -f1))"
  rm -rf "$APP/Vendor/opencv"; mkdir -p "$APP/Vendor/opencv"
  unzip -q -o "$WORK/opencv2.framework.zip" -d "$APP/Vendor/opencv"
  test -f "$APP/Vendor/opencv/opencv2.framework/opencv2" || { echo "[prepare] ERROR: OpenCV framework missing binary"; exit 1; }
else
  echo "[prepare] WARNING: OpenCV framework not available (ci-output-opencv-ios)"
fi

mkdir -p "$WORK/wheels"
WHEELS="$ROOT/ci-inputs/wheels"
if [ -s "$WHEELS/pillow.tar.gz" ]; then
  echo "[prepare] installing PIL from ci-inputs/wheels/pillow.tar.gz ($(du -h "$WHEELS/pillow.tar.gz" | cut -f1))"
  tar -xzf "$WHEELS/pillow.tar.gz" -C "$SITE"
  rm -rf "$SITE/PIL/__pycache__"
elif fetch_ci_file ci-output-pillow pillow.tar.gz "$WORK/wheels/pillow.tar.gz"; then
  echo "[prepare] installing PIL from ci-output-pillow ($(du -h "$WORK/wheels/pillow.tar.gz" | cut -f1))"
  tar -xzf "$WORK/wheels/pillow.tar.gz" -C "$SITE"
  rm -rf "$SITE/PIL/__pycache__"
else
  echo "[prepare] WARNING: pillow.tar.gz not available yet"
fi
if [ -s "$WHEELS/scipy.tar.gz" ]; then
  echo "[prepare] installing scipy from ci-inputs/wheels/scipy.tar.gz ($(du -h "$WHEELS/scipy.tar.gz" | cut -f1))"
  tar -xzf "$WHEELS/scipy.tar.gz" -C "$SITE"
elif fetch_ci_file ci-output-scipy scipy.tar.gz "$WORK/wheels/scipy.tar.gz"; then
  echo "[prepare] installing scipy from ci-output-scipy ($(du -h "$WORK/wheels/scipy.tar.gz" | cut -f1))"
  tar -xzf "$WORK/wheels/scipy.tar.gz" -C "$SITE"
else
  echo "[prepare] WARNING: scipy.tar.gz not available yet"
fi
if [ -s "$WHEELS/psutil.tar.gz" ]; then
  echo "[prepare] installing psutil from ci-inputs/wheels/psutil.tar.gz ($(du -h "$WHEELS/psutil.tar.gz" | cut -f1))"
  tar -xzf "$WHEELS/psutil.tar.gz" -C "$SITE"
elif fetch_ci_file ci-output-psutil psutil.tar.gz "$WORK/wheels/psutil.tar.gz"; then
  echo "[prepare] installing psutil from ci-output-psutil ($(du -h "$WORK/wheels/psutil.tar.gz" | cut -f1))"
  tar -xzf "$WORK/wheels/psutil.tar.gz" -C "$SITE"
else
  echo "[prepare] WARNING: psutil.tar.gz not available yet"
fi
# cv2 compatibility layer（纯 Python，NumPy/SciPy/Pillow 后端；无需编译）
if [ -d "$ROOT/ios-native/python-packages/cv2" ]; then
  echo "[prepare] installing cv2 compatibility layer"
  rm -rf "$SITE/cv2" "$SITE/cv2-4.13.0.92.dist-info"
  cp -R "$ROOT/ios-native/python-packages/cv2" "$SITE/cv2"
  cp -R "$ROOT/ios-native/python-packages/cv2-4.13.0.92.dist-info" "$SITE/" 2>/dev/null || true
  cp "$ROOT/ios-native/python-packages/m7a_ai.py" "$SITE/m7a_ai.py"
  cp "$ROOT/ios-native/python-packages/m7a_diag.py" "$SITE/m7a_diag.py"
fi
ls "$SITE" | head -30

ls "$APP/Resources/python-runtime/lib/python3.15/site-packages" | head -20

echo "[prepare] fetching March7thAssistant ($M7A_REPO @ $M7A_REF)"
SRC="$WORK/m7a"
mkdir -p "$SRC"
if git clone --depth 1 --filter=blob:none --sparse "$M7A_REPO" "$SRC/repo" 2>/dev/null; then
  if [ "$M7A_REF" != "main" ]; then
    git -C "$SRC/repo" fetch -q --depth 1 origin "$M7A_REF" 2>/dev/null && git -C "$SRC/repo" checkout -q FETCH_HEAD || echo "[prepare] WARNING: pin $M7A_REF fetch failed, using default branch"
  fi
  git -C "$SRC/repo" sparse-checkout set module tasks utils assets/config assets/cloud assets/model assets/locales assets/images assets/audio assets/logo assets/agent assets/screenshot assets/app >/dev/null 2>&1 || true
  for d in module tasks utils; do [ -d "$SRC/repo/$d" ] && cp -R "$SRC/repo/$d" "$APP/Resources/m7a-src/$d"; done
  for f in main.py dynamic_guide.py; do [ -f "$SRC/repo/$f" ] && cp "$SRC/repo/$f" "$APP/Resources/m7a-src/$f"; done
  mkdir -p "$APP/Resources/m7a-src/assets"
  for d in config cloud model locales images audio logo agent screenshot app; do [ -d "$SRC/repo/assets/$d" ] && cp -R "$SRC/repo/assets/$d" "$APP/Resources/m7a-src/assets/$d"; done
else
  echo "[prepare] sparse clone failed; falling back to codeload tarball"
  mkdir -p "$SRC/x"
  curl -fSL --retry 3 -o "$SRC/m7a.tar.gz" "https://codeload.github.com/moesnow/March7thAssistant/tar.gz/refs/heads/$M7A_REF"
  tar -xzf "$SRC/m7a.tar.gz" -C "$SRC/x" --strip-components=1
  for d in module tasks utils; do [ -d "$SRC/x/$d" ] && cp -R "$SRC/x/$d" "$APP/Resources/m7a-src/$d"; done
  for f in main.py dynamic_guide.py; do [ -f "$SRC/x/$f" ] && cp "$SRC/x/$f" "$APP/Resources/m7a-src/$f"; done
  mkdir -p "$APP/Resources/m7a-src/assets"
  for d in config cloud model locales images audio logo agent screenshot app; do [ -d "$SRC/x/assets/$d" ] && cp -R "$SRC/x/assets/$d" "$APP/Resources/m7a-src/assets/$d"; done
fi
cp "$APP/Python/m7a_ios.py" "$APP/Resources/m7a-src/m7a_ios.py"
if [ ! -f "$APP/Resources/m7a-src/main.py" ]; then
  echo "[prepare] ERROR: March7thAssistant main.py missing after copy"; ls "$APP/Resources/m7a-src"; exit 1
fi
if [ ! -d "$APP/Resources/m7a-src/assets/images" ] || [ -z "$(ls -A "$APP/Resources/m7a-src/assets/images" 2>/dev/null)" ]; then
  echo "[prepare] WARNING: assets/images missing (template matching will fail)"
fi
echo "[prepare] m7a assets: $(ls "$APP/Resources/m7a-src/assets" | tr '\n' ' ')"
# iOS 适配补丁：config 默认 webkit、cloud_webkit 附着 App 内置 WKWebView 宿主、不退出 App
if [ -f "$ROOT/ci/patches/m7a-ios.patch" ]; then
  echo "[prepare] applying March7thAssistant iOS patch (WKWebView host attach)"
  patch -p1 -d "$APP/Resources/m7a-src" --no-backup-if-mismatch < "$ROOT/ci/patches/m7a-ios.patch" || echo "[prepare] WARNING: m7a-ios.patch partially failed"
fi
if [ -f "$ROOT/ci/patches/m7a-ios-game-enter.patch" ]; then
  echo "[prepare] applying March7thAssistant iOS patch (skip click_enter when already in game)"
  patch -p1 -d "$APP/Resources/m7a-src" --no-backup-if-mismatch < "$ROOT/ci/patches/m7a-ios-game-enter.patch" || echo "[prepare] WARNING: m7a-ios-game-enter.patch partially failed"
fi
if [ -f "$ROOT/ci/patches/m7a-ios-native-frame.patch" ]; then
  echo "[prepare] applying March7thAssistant iOS patch (native video frame + fast screen scan + click_enter first)"
  patch -p1 -d "$APP/Resources/m7a-src" --no-backup-if-mismatch < "$ROOT/ci/patches/m7a-ios-native-frame.patch" || echo "[prepare] WARNING: m7a-ios-native-frame.patch partially failed"
fi
if [ -f "$ROOT/ci/patches/m7a-ios-ai-native.patch" ]; then
  echo "[prepare] applying m7a-ios-ai-native.patch"
  patch -p1 -d "$APP/Resources/m7a-src" --no-backup-if-mismatch < "$ROOT/ci/patches/m7a-ios-ai-native.patch" || echo "[prepare] WARNING: m7a-ios-ai-native.patch partially failed"
fi
# iOS 版 rapidocr 兼容层（Swift Vision OCR 后端，替换 onnxruntime/OpenVINO/ncnn）
if [ -d "$APP/Python/rapidocr_shim/rapidocr" ]; then
  echo "[prepare] installing rapidocr shim (Vision OCR backend)"
  rm -rf "$SITE/rapidocr"
  cp -R "$APP/Python/rapidocr_shim/rapidocr" "$SITE/rapidocr"
fi
# 纯 Python 依赖（无 C 扩展的 wheel，可直接用于 iOS）：
#   ruamel.yaml 配置 / selenium 云游戏控制及其纯 Python 依赖 / 其余任务工具包
mkdir -p "$APP/Resources/m7a-src/_vendor"
PURE_DEPS=(ruamel.yaml markdown polib qrcode websocket-client openpyxl pypac pycryptodomex selenium trio trio-websocket wsproto h11 outcome sortedcontainers attrs sniffio PySocks python-socks typing_extensions)
python3 -m pip install --quiet --disable-pip-version-check --no-deps --target "$APP/Resources/m7a-src/_vendor" "${PURE_DEPS[@]}" 2>&1 | tail -5 \
  || pip3 install --quiet --disable-pip-version-check --no-deps --target "$APP/Resources/m7a-src/_vendor" "${PURE_DEPS[@]}" 2>&1 | tail -5 \
  || echo "[prepare] WARNING: pure-python deps install skipped"
# 清理 pip 可能带进来的 Linux 原生 .so（iOS 不可用，保留源码即可）
find "$APP/Resources/m7a-src/_vendor" -name '*.so' -delete 2>/dev/null || true
ls "$APP/Resources/m7a-src/_vendor" | head -5
find "$APP/Resources/m7a-src" -name '__pycache__' -type d -prune -exec rm -rf {} + 2>/dev/null || true
rm -rf "$APP/Resources/m7a-src/.git"
echo "[prepare] m7a-src tree:"; ls "$APP/Resources/m7a-src"; du -sh "$APP/Resources/m7a-src"
echo "[prepare] done"
