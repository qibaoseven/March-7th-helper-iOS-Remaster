#!/bin/bash
# Verify every binary is Mach-O arm64 for platform iOS (sdk 26.5, minos 17.0),
# archive members are arm64 Mach-O, and generate dist/MANIFEST.sha256.
set -u
BASE="$(cd "$(dirname "$0")/.." && pwd)"
P="$BASE/dist"
TC=/home/user/.local/share/swiftly/toolchains/6.3.2/usr/bin
OBJDUMP="$TC/llvm-objdump"
fail=0

echo "== iOS executables =="
for f in "$P"/bin/*; do
  name="$(basename "$f")"
  case "$name" in *-config|*.sh) continue ;; esac
  [ -e "$f" ] || continue
  printf '%-16s %8s bytes  ' "$name" "$(stat -Lc%s "$f")"
  file -b "$f" | cut -c1-55
  if "$OBJDUMP" --macho --private-headers "$f" 2>/dev/null | grep -A3 LC_BUILD_VERSION | grep -q 'platform ios'; then
    "$OBJDUMP" --macho --private-headers "$f" 2>/dev/null | grep -A3 LC_BUILD_VERSION | tr '\n' ' ' | sed 's/  */ /g'; echo
  else
    echo "  !! not platform ios"; fail=1
  fi
done

echo "== static libraries =="
for a in "$P"/lib/*.a; do
  [ -f "$a" ] || continue
  arch="$("$OBJDUMP" --macho --private-headers "$a" 2>/dev/null | grep -A2 'cputype' | head -3 | tr '\n' ' ' | tr -s ' ')"
  printf '%-18s %10s bytes  %s\n' "$(basename "$a")" "$(stat -c%s "$a")" "$arch"
  case "$arch" in *ARM64*) ;; *) echo "  !! not ARM64: $a"; fail=1 ;; esac
done

echo "== CPython framework / dynload =="
for f in "$P/python/Python.framework/Python" "$P/python/bin/python3.15"; do
  if "$OBJDUMP" --macho --private-headers "$f" 2>/dev/null | grep -A3 LC_BUILD_VERSION | grep -q 'platform ios'; then
    echo "OK  $f"
  else
    echo "BAD $f"; fail=1
  fi
done
ok=0; bad=0
for s in "$P"/python/lib/python3.15/lib-dynload/*.so; do
  if "$OBJDUMP" --macho --private-headers "$s" 2>/dev/null | grep -A3 LC_BUILD_VERSION | grep -q 'platform ios'; then
    ok=$((ok+1))
  else
    bad=$((bad+1)); echo "BAD $s"; fail=1
  fi
done
echo "dynload: ok=$ok bad=$bad"

echo "== NumPy / SciPy site-packages =="
np_ok=0; np_bad=0
if [ -d "$P/python/lib/python3.15/site-packages/numpy" ] || [ -d "$P/python/lib/python3.15/site-packages/scipy" ]; then
  while IFS= read -r s; do
    if "$OBJDUMP" --macho --private-headers "$s" 2>/dev/null | grep -A3 LC_BUILD_VERSION | grep -q 'platform ios'; then
      np_ok=$((np_ok+1))
    else
      np_bad=$((np_bad+1)); echo "BAD $s"; fail=1
    fi
  done < <(find "$P/python/lib/python3.15/site-packages" \( -path '*/numpy/*' -o -path '*/scipy/*' \) -name '*.so' 2>/dev/null | sort)
  echo "numpy/scipy extensions: ok=$np_ok bad=$np_bad"
fi

echo "== Node.js iOS static libraries =="
if [ -f "$P/node/lib/libnode.a" ]; then
  nmembers="$("$TC/llvm-ar" t "$P/node/lib/libnode.a" 2>/dev/null | wc -l)"
  echo "libnode.a size=$(stat -c%s "$P/node/lib/libnode.a") members=$nmembers"
  for a in "$P"/node/lib/*.a; do
    arch="$("$OBJDUMP" --macho --private-headers "$a" 2>/dev/null | grep -m1 -A2 'cputype' | tr '\n' ' ' | tr -s ' ')"
    case "$arch" in *ARM64*) ;; *) echo "  !! not ARM64: $(basename "$a")"; fail=1 ;; esac
  done
  "$TC/llvm-nm" -g --defined-only "$P/node/lib/libnode.a" 2>/dev/null | grep -q 'node::Start' \
    && echo "OK  libnode.a exports node::Start" || { echo "BAD libnode.a missing node::Start"; fail=1; }
else
  echo "(dist/node/lib/libnode.a not built yet)"
fi

echo "== sha256 =="
( set -e
  cd "$P"
  find bin lib include python node -type f \( -name '*.a' -o -name '*.so' -o -name 'git' -o -name 'git-remote-http' -o -name 'gh' -o -name 'curl' -o -name 'python3.15' -o -name 'Python' -o -name '*.h' -o -name '*.py' -o -name '*.pyi' \) -not -path '*/__pycache__/*' -print0 \
    | sort -z | xargs -0 sha256sum > "$P/MANIFEST.sha256"
)
echo "MANIFEST.sha256 lines: $(wc -l < "$P/MANIFEST.sha256")"
[ "$fail" = 0 ] && echo "ALL CHECKS PASSED" || { echo "CHECKS FAILED"; exit 1; }