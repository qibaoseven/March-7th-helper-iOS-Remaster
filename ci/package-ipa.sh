#!/bin/bash
# package-ipa.sh <build-dir> <out-ipa> <display-name> <bundle-id> [verify-file]
set -euo pipefail
BUILD_DIR="$1"
OUT_IPA="$2"
DISPLAY_NAME="$3"
BUNDLE_ID="$4"
VERIFY="${5:-}"
APP="$(find "$BUILD_DIR" -maxdepth 1 -type d -name '*.app' | head -n1)"
if [ -z "$APP" ] || [ ! -d "$APP" ]; then
  echo "APP_NOT_FOUND in $BUILD_DIR" >&2
  exit 1
fi
if [ -n "$DISPLAY_NAME" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $DISPLAY_NAME" "$APP/Info.plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Add :CFBundleDisplayName string $DISPLAY_NAME" "$APP/Info.plist"
fi
if [ -n "$BUNDLE_ID" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID" "$APP/Info.plist" 2>/dev/null || true
fi
# Embed dynamic Python.framework (the Python .so extensions link @rpath/Python.framework/Python).
PYFW="$(cd "$(dirname "$0")/.." && pwd)/ios-webview-host/Vendor/python/Python.framework"
if [ -d "$PYFW" ]; then
  mkdir -p "$APP/Frameworks"
  rm -rf "$APP/Frameworks/Python.framework"
  cp -R "$PYFW" "$APP/Frameworks/"
fi
if [ -n "$VERIFY" ]; then
  {
    echo "APP=$APP"
    file "$APP/$(basename "$APP" .app)" || true
    echo '--- otool -L ---'
    otool -L "$APP/$(basename "$APP" .app)" 2>/dev/null || true
    echo '--- LC_BUILD_VERSION ---'
    otool -arch arm64 -l "$APP/$(basename "$APP" .app)" 2>/dev/null | grep -E 'LC_BUILD_VERSION|platform|minos' -A3 || true
    echo '--- Info.plist ---'
    plutil -p "$APP/Info.plist" || true
    echo '--- ai-model ---'
    find "$APP/ai-model" -maxdepth 2 -type f -exec ls -lh {} \; 2>/dev/null || true
    echo '--- Opencv symbols ---'
    nm -arch arm64 "$APP/$(basename "$APP" .app)" 2>/dev/null | grep -m3 -i 'matchTemplate\|OpenCV' || true
  } > "$VERIFY" 2>&1 || true
fi
rm -rf Payload
mkdir -p Payload
cp -R "$APP" Payload/
mkdir -p "$(dirname "$OUT_IPA")"
rm -f "$OUT_IPA"
zip -qry -y "$OUT_IPA" Payload
rm -rf Payload
DSYM="${APP}.dSYM"
if [ -d "$DSYM" ]; then
  rm -f "${OUT_IPA%.ipa}-dSYM.zip"
  zip -qry -y "${OUT_IPA%.ipa}-dSYM.zip" "$DSYM"
fi
echo "PACKAGED $OUT_IPA"
