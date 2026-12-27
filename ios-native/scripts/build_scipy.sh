#!/bin/bash
# Cross-build SciPy 1.18.1 for iOS 17+ arm64 (no Fortran needed: SciPy 1.18
# uses external BLAS/LAPACK and skips the deprecated scipy.odr when
# -D_without-fortran=true).  BLAS/LAPACK comes from Apple's Accelerate
# framework through a small pkg-config descriptor and a patch that teaches
# SciPy about iOS Accelerate.  Pythran is disabled, so no host JIT at build time.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOCAL=/home/user/.local
SRC="$LOCAL/src/scipy"
BUILD="$LOCAL/build/scipy-ios"
VENV="$LOCAL/venv-scipy"
VER=1.18.1
HOST_PY=/home/user/tools/python3.15/bin/python3.15

[ -d "$ROOT/dist/python/lib/python3.15/site-packages/numpy" ] || { echo "build NumPy first (build_numpy.sh)"; exit 1; }

if [ ! -x "$VENV/bin/python" ]; then
  "$HOST_PY" -m venv "$VENV"
  "$VENV/bin/pip" -q install --upgrade pip
  "$VENV/bin/pip" -q install \
    'Cython>=3.2.0,<3.3.0' 'pybind11>=2.13.2,<3.1.0' 'pythran>=0.19.0,<0.20.0' \
    meson-python meson ninja packaging pkgconfig 'numpy==2.5.5'
fi

mkdir -p "$SRC"
if [ ! -d "$SRC/scipy-$VER" ]; then
  curl -fL --retry 3 -sS "https://files.pythonhosted.org/packages/source/s/scipy/scipy-$VER.tar.gz" -o "$SRC/scipy-$VER.tar.gz"
  tar xzf "$SRC/scipy-$VER.tar.gz" -C "$SRC"
  ( cd "$SRC/scipy-$VER" && patch -p1 < "$ROOT/patches/scipy-1.18.1-ios.patch" )
fi
SCIPY_SRC="$SRC/scipy-$VER"
NUMPY_SRC="$LOCAL/src/numpy/numpy-2.5.5"
MESON="$NUMPY_SRC/vendored-meson/meson/meson.py"

# Minimal xcrun stub for Meson/Apple tooling on Linux.
mkdir -p "$LOCAL/bin"
cat > "$LOCAL/bin/xcrun" <<'EOF'
#!/bin/sh
echo "26.5"
exit 0
EOF
chmod +x "$LOCAL/bin/xcrun"

# pkg-config descriptor for iOS Accelerate (BLAS + LAPACK, new LAPACK ABI).
cat > "$ROOT/dist/lib/pkgconfig/apple_accel.pc" <<EOF
prefix=$ROOT/dist
Name: apple_accel
Description: Apple Accelerate framework (BLAS/LAPACK via ACCELERATE_NEW_LAPACK)
Version: 26.5
Libs: -framework Accelerate
Cflags: -DACCELERATE_NEW_LAPACK
EOF

export PATH="$VENV/bin:$ROOT/toolchain:$LOCAL/bin:$PATH"
export PKG_CONFIG_PATH="$ROOT/dist/lib/pkgconfig:$ROOT/dist/python/lib/python3.15/site-packages/numpy/_core/lib/pkgconfig:$VENV/lib/python3.15/site-packages/pybind11/share/pkgconfig"
export IPHONEOS_DEPLOYMENT_TARGET=17.0
export IPHONEOS_SDK_VERSION=26.5
rm -rf "$BUILD"; mkdir -p "$BUILD"
"$VENV/bin/python" "$MESON" setup "$SCIPY_SRC" "$BUILD" \
  --cross-file "$ROOT/toolchain/ios-scipy-cross.ini" \
  -Dbuildtype=release -Dblas=accelerate -Dlapack=accelerate \
  -D_without-fortran=true -Duse-pythran=false -Duse-system-libraries=auto \
  --prefix="$ROOT/dist/python"
ninja -C "$BUILD" -j"${JOBS:-2}"
"$VENV/bin/python" "$MESON" install -C "$BUILD" --no-rebuild --destdir /
echo "SciPy $VER installed into $ROOT/dist/python"