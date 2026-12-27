#!/bin/bash
# Assemble a slim darwin.artifactbundle (arm64-apple-ios only) in
# $XDG_CONFIG_HOME/swiftpm/swift-sdks/darwin.artifactbundle so that xtool can
# cross-build iOS apps on Linux without an Xcode.xip.
#
# Inputs:
#   ci-inputs/xtool-ios-tools.tar.xz  — toolset (dsymutil, llvm-lib, ld64.lld wrapper),
#                                       iphoneos swift compat libs, OpenAppleMacrosServer, metadata
#   ci-inputs/iPhoneOS26.5.sdk.zip    — the iOS SDK
#   ci-env/ld64/bin/orig/ld64.lld     — real ld64.lld from ci-toolchain.tar.xz (setup_toolchain)
#   $1                                — extracted Swift toolchain root (contains usr/)
set -euo pipefail

ROOT="${GITHUB_WORKSPACE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
INPUTS="$ROOT/ci-inputs"
TC="${1:?usage: setup-darwin-sdk.sh <swift-toolchain-root>}"
TC_SWIFT="$TC/usr/lib/swift"
TC_CLANG="$TC/usr/lib/clang/21"
export XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
B="$XDG_CONFIG_HOME/swiftpm/swift-sdks/darwin.artifactbundle"

[ -x "$TC/usr/bin/swiftc" ] || { echo "swiftc not found under $TC/usr/bin" >&2; exit 1; }
[ -d "$TC_SWIFT" ] || { echo "swift resource dir not found: $TC_SWIFT" >&2; exit 1; }
[ -d "$TC_CLANG" ] || { echo "clang resource dir not found: $TC_CLANG" >&2; exit 1; }

mkdir -p "$(dirname "$B")"
rm -rf "$B"
tar -xJf "$INPUTS/xtool-ios-tools.tar.xz" -C "$(dirname "$B")"

PLAT="$B/Developer/Platforms/iPhoneOS.platform"
SDKS="$PLAT/Developer/SDKs"
rm -rf "$SDKS"; mkdir -p "$SDKS"
TMP_UNZIP="$(mktemp -d)"
unzip -q "$INPUTS/iPhoneOS26.5.sdk.zip" -d "$TMP_UNZIP"
SDK="$(find "$TMP_UNZIP" -maxdepth 4 -type d -name 'iPhoneOS26.5.sdk' | head -n1)"
[ -n "$SDK" ] || { echo "iPhoneOS26.5.sdk not found in zip" >&2; exit 1; }
mv "$SDK" "$SDKS/iPhoneOS26.5.sdk"
rm -rf "$TMP_UNZIP"
ln -sfn iPhoneOS26.5.sdk "$SDKS/iPhoneOS.sdk"
mkdir -p "$PLAT/Developer/usr/lib/swift/host" "$PLAT/Developer/usr/lib/swift/iphoneos" "$PLAT/Developer/usr/lib"

TLIB="$B/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib"
for d in "$TC_SWIFT"/*; do
  name="$(basename "$d")"
  [ -e "$TLIB/swift/$name" ] || ln -sfn "$d" "$TLIB/swift/$name"
done
rm -rf "$TLIB/clang"
ln -sfn "$TC_CLANG" "$TLIB/clang"

if [ -f "$ROOT/ci-env/ld64/bin/orig/ld64.lld" ]; then
  mkdir -p "$B/toolset/bin/orig"
  ln -sfn "$ROOT/ci-env/ld64/bin/orig/ld64.lld" "$B/toolset/bin/orig/ld64.lld"
else
  echo "WARNING: ci-env/ld64/bin/orig/ld64.lld missing (did setup_toolchain run?)" >&2
fi
chmod +x "$B/toolset/bin/ld64.lld" "$B/toolset/bin/dsymutil" "$B/toolset/bin/llvm-lib" 2>/dev/null || true
chmod +x "$B/OpenAppleMacrosServer" 2>/dev/null || true

python3 - "$B" <<'PY'
import json, sys
B = sys.argv[1]
sdk = "Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS26.5.sdk"
sdk_json = {
    "schemaVersion": "4.0",
    "targetTriples": {
        "arm64-apple-ios": {
            "swiftStaticResourcesPath": "Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift_static",
            "toolsetPaths": ["toolset.json"],
            "sdkRootPath": sdk,
            "includeSearchPaths": ["Developer/Platforms/iPhoneOS.platform/Developer/usr/lib"],
            "librarySearchPaths": ["Developer/Platforms/iPhoneOS.platform/Developer/usr/lib"],
            "swiftResourcesPath": "Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift",
        }
    },
}
json.dump(sdk_json, open(f"{B}/swift-sdk.json", "w"))
base_opts = [
    f"-I{B}/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/shims",
    f"-I{B}/{sdk}/usr/lib/swift",
    # iOS 26.5 SDK CF headers expect this compiler macro from newer Apple clang;
    # Swift 6.3.2's bundled clang supports swift_attr but does not predefine it.
    "-Xcc", "-D__SWIFT_ATTR_SUPPORTS_SENDABLE_DECLS=1",
]
for name, extra in [
    ("toolset.json", base_opts + ["-Xfrontend", "-enable-cross-import-overlays", "-use-ld=lld"]),
    ("toolset-swb.json", base_opts + ["-Xfrontend", "-enable-cross-import-overlays"]),
]:
    json.dump({
        "schemaVersion": "1.0",
        "rootPath": "toolset/bin",
        "linker": {"path": "ld64.lld"},
        "librarian": {"path": "llvm-lib"},
        "swiftCompiler": {"extraCLIOptions": extra},
    }, open(f"{B}/{name}", "w"), indent=2)
print("wrote swift-sdk.json / toolset.json / toolset-swb.json")
PY

echo "darwin.artifactbundle ready at $B"
du -sh "$B"
