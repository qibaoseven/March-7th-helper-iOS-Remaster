#!/bin/bash
# Cross-build NumPy 2.5.5 for iOS 17+ arm64 and install it into dist/python.
# Uses vendored Meson 1.12 from the NumPy sdist (supports ios target),
# Accelerate flags are requested but NumPy gracefully falls back to its
# bundled C lapack_lite if the cross pkg-config probe cannot find Accelerate.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOCAL=/home/user/.local
SRC="$LOCAL/src/numpy"
BUILD="$LOCAL/build/numpy-ios"
VENV="$LOCAL/venv-numpy"
VER=2.5.5
HOST_PY=/home/user/tools/python3.15/bin/python3.15

[ -d "$ROOT/dist/python/lib/python3.15" ] || { echo "build CPython first (build_python.sh)"; exit 1; }

if [ ! -x "$VENV/bin/python" ]; then
  "$HOST_PY" -m venv "$VENV"
  "$VENV/bin/pip" -q install --upgrade pip
  "$VENV/bin/pip" -q install meson-python ninja cython pkgconfig packaging
fi

mkdir -p "$SRC"
if [ ! -d "$SRC/numpy-$VER" ]; then
  curl -fL --retry 3 -sS "https://files.pythonhosted.org/packages/source/n/numpy/numpy-$VER.tar.gz" -o "$SRC/numpy-$VER.tar.gz"
  tar xzf "$SRC/numpy-$VER.tar.gz" -C "$SRC"
fi
NUMPY_SRC="$SRC/numpy-$VER"
MESON="$NUMPY_SRC/vendored-meson/meson/meson.py"

export PATH="$VENV/bin:$ROOT/toolchain:$PATH"
export PKG_CONFIG_LIBDIR="$ROOT/dist/lib/pkgconfig"
rm -rf "$BUILD"; mkdir -p "$BUILD"
"$VENV/bin/python" "$MESON" setup "$NUMPY_SRC" "$BUILD" \
  --cross-file "$ROOT/toolchain/ios-meson-cross.ini" \
  -Dblas=accelerate -Dlapack=accelerate \
  -Ddisable-threading=true -Dcpu-baseline=neon -Dcpu-dispatch=max \
  -Dpython.install_env=auto \
  -Dpython.platlibdir=lib/python3.15/site-packages \
  -Dpython.purelibdir=lib/python3.15/site-packages \
  --prefix="$ROOT/dist/python"
ninja -C "$BUILD" -j"${JOBS:-2}"
"$VENV/bin/python" "$MESON" install -C "$BUILD" --no-rebuild --destdir /
echo "NumPy $VER installed into $ROOT/dist/python"