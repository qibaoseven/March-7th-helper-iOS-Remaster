#!/bin/bash
# Shared helpers for GitHub Actions iOS cross builds.
set -euo pipefail

ROOT="${GITHUB_WORKSPACE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
IOROOT="$ROOT/ios-native"
INPUTS="$ROOT/ci-inputs"
CIENV="$ROOT/ci-env"
WORK="$ROOT/work"

setup_toolchain() {
  mkdir -p "$CIENV" "$WORK"
  if [ ! -x "$CIENV/clang24/bin/clang-24" ]; then
    tar -xJf "$INPUTS/ci-toolchain.tar.xz" -C "$CIENV"
  fi
  if [ ! -d "$CIENV/sdk" ]; then
    mkdir -p "$CIENV/sdk"
    unzip -q "$INPUTS/iPhoneOS26.5.sdk.zip" -d "$CIENV/sdk"
  fi
  IOS_SDK="$(find "$CIENV/sdk" -maxdepth 4 -type d -name 'iPhoneOS26.5.sdk' | head -n1)"
  [ -n "$IOS_SDK" ] || { echo "iPhoneOS26.5.sdk not found after unzip" >&2; exit 1; }
  local clang="$CIENV/clang24/bin/clang-24"
  local loader="$CIENV/clang24/root/usr/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2"
  patchelf --set-interpreter "$loader" "$clang"
  patchelf --force-rpath --set-rpath '$ORIGIN/../lib/x64:$ORIGIN/../root/usr/lib/x86_64-linux-gnu' "$clang"
  export IOS_SDK
  export IOS_CLANG24="$clang"
  export IOS_CLANG24XX="$CIENV/clang24/bin/clang++-24"
  export IOS_LD="$CIENV/ld64/bin/ld64.lld"
  export IOS_MIN_OS=17.0
  export IOS_SDK_VERSION=26.5
  mkdir -p "$CIENV/bin"
  export PATH="$CIENV/bin:$IOROOT/toolchain:$PATH"
  echo "IOS_SDK=$IOS_SDK"
  "$clang" --version | head -n2
  "$IOS_LD" --version 2>&1 | head -n1 || true
}
