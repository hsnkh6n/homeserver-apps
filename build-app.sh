#!/bin/bash
# Build "Home Server.app" (the Mac app) from this Swift package.
#   ./build-app.sh            → build/Home Server.app (ad-hoc signed)
#   SIGN="Developer ID Application: …" ./build-app.sh   → signed with your identity
#   ./build-app.sh install    → also copies it to /Applications
set -euo pipefail
cd "$(dirname "$0")"

# Prefer full Xcode's toolchain when it's installed (it has every SwiftUI
# plugin); the Command Line Tools work too.
if [ -z "${DEVELOPER_DIR:-}" ]; then
  for x in /Applications/Xcode.app /Applications/Xcode-beta.app; do
    if [ -d "$x/Contents/Developer" ]; then export DEVELOPER_DIR="$x/Contents/Developer"; break; fi
  done
fi
echo "› toolchain: ${DEVELOPER_DIR:-$(xcode-select -p)}"
echo "› swift build (release)"
swift build -c release
BIN="$(swift build -c release --show-bin-path)/HomeServer"

APP="build/Home Server.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/HomeServer"
cp Resources/macOS/Info.plist "$APP/Contents/Info.plist"

if [ -f Resources/AppIcon-1024.png ] && command -v iconutil >/dev/null; then
  ICONSET="build/AppIcon.iconset"
  rm -rf "$ICONSET"; mkdir -p "$ICONSET"
  for s in 16 32 128 256 512; do
    sips -z $s $s Resources/AppIcon-1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) Resources/AppIcon-1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
fi

echo "› codesign (${SIGN:-ad-hoc})"
codesign --force --options runtime --timestamp=none \
  --entitlements Resources/macOS/HomeServer.entitlements \
  --sign "${SIGN:--}" "$APP"
codesign --verify --strict "$APP"

echo "› self-test: Secure Enclave keys"
"$APP/Contents/MacOS/HomeServer" --self-test || true

if [ "${1:-}" = "install" ]; then
  rm -rf "/Applications/Home Server.app"
  cp -R "$APP" /Applications/
  echo "› installed to /Applications/Home Server.app"
fi
echo "✓ $APP"
