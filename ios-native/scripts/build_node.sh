#!/bin/bash
# Cross-build Node.js 26.15.1 for iOS 17+ arm64 without a Mac.
#
# - Uses Node 26's own configure.py --dest-os=ios + gyp ninja generator.
# - Host tools (torque/mksnapshot/...) are built with the Linux host compiler;
#   target objects are built with Clang 24 + Nyxian iPhoneOS26.5 SDK via the
#   ios-clang24 wrapper.
# - V8 runs in jitless mode (--jitless baked into node_v8_options; no runtime
#   JIT / wasm / code cache), suitable for iOS W^X enforcement.
# - --with-intl=none because iOS has no usable ICU data/toolchain here.
# - Only libnode.a + its static dependencies are installed under dist/node.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOCAL=/home/user/.local
SRC="$LOCAL/src/node26"
D="$SRC/node-v26.15.1"
VER=26.15.1
HOST_PY=/home/user/tools/python3.15/bin/python3.15

mkdir -p "$SRC"
if [ ! -d "$D" ]; then
  curl -fL --retry 3 -sS "https://nodejs.org/dist/v$VER/node-v$VER.tar.gz" -o "$SRC/node-v$VER.tar.gz"
  tar xzf "$SRC/node-v$VER.tar.gz" -C "$SRC"
  ( cd "$D" && patch -p1 < "$ROOT/patches/node-v26.15.1-ios.patch" )
fi

# gyp's ios make/ninja generator invokes Apple's libtool for static archives.
mkdir -p "$LOCAL/bin"
cp "$ROOT/toolchain/libtool" "$LOCAL/bin/libtool"
chmod +x "$LOCAL/bin/libtool"

export CC="$ROOT/toolchain/ios-clang24" CXX="$ROOT/toolchain/ios-clang++24"
export CC_target="$CC" CXX_target="$CXX" CC_host=/usr/bin/cc CXX_host=/usr/bin/c++
export AR="$ROOT/toolchain/ios-ar" LD="$CC"
export PATH="$LOCAL/bin:$PATH"
export GYP_DEFINES="target_arch=arm64 host_arch=x64 host_os=linux target_os=ios v8_enable_turbofan=0 v8_enable_maglev=0 v8_enable_sparkplug=0 v8_enable_webassembly=0 v8_enable_lite_mode=1"
export IPHONEOS_DEPLOYMENT_TARGET=17.0

cd "$D"
"$HOST_PY" configure.py \
  --dest-os=ios --dest-cpu=arm64 --with-intl=none --cross-compiling \
  --openssl-no-asm --v8-lite-mode --v8-options=--jitless \
  --without-node-code-cache --without-node-snapshot --ninja
ninja -C out/Release -j"${JOBS:-2}"

OUT="$ROOT/dist/node"
rm -rf "$OUT"; mkdir -p "$OUT/lib" "$OUT/include/node" "$OUT/include/node/openssl"
cp out/Release/obj/libnode.a out/Release/obj/libnode_base.a "$OUT/lib/"
# Target-side static dependencies required when embedding libnode.a.
find out/Release/obj -name '*.a' -not -path 'out/Release/obj.host/*' \
  -exec cp -n {} "$OUT/lib/" \;
# Headers: Node public headers, V8 headers, libuv and selected deps headers.
cp src/*.h "$OUT/include/node/" 2>/dev/null || true
cp deps/v8/include/v8*.h "$OUT/include/node/" 2>/dev/null || true
mkdir -p "$OUT/include/node/uv"
cp deps/uv/include/*.h "$OUT/include/node/uv/" 2>/dev/null || true
cp -r deps/openssl/openssl/include/openssl "$OUT/include/node/" 2>/dev/null || true
cp deps/zlib/zlib.h deps/zlib/zconf.h "$OUT/include/node/" 2>/dev/null || true
echo "Node.js $VER installed into $OUT"
ls -lh "$OUT/lib/libnode.a"