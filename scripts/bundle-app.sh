#!/bin/bash
# Wraps the WalleBar binary into a menu-bar-only .app (needed for notifications with buttons).
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG=${CONFIG:-release}
OUT=${1:-.build/WalleBar.app}

# UNIVERSAL=1 builds for Apple silicon and Intel (for releases).
ARCH=()
[[ "${UNIVERSAL:-}" == 1 ]] && ARCH=(--arch arm64 --arch x86_64)
swift build -c "$CONFIG" ${ARCH[@]+"${ARCH[@]}"} --product WalleBar >/dev/null
swift build -c "$CONFIG" ${ARCH[@]+"${ARCH[@]}"} --product walle >/dev/null
BIN=$(swift build -c "$CONFIG" ${ARCH[@]+"${ARCH[@]}"} --show-bin-path)
VERSION=$(grep -m1 'let version' Sources/walle/main.swift | sed 's/.*"\(.*\)".*/\1/')

rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"
cp "$BIN/WalleBar" "$OUT/Contents/MacOS/WalleBar"
cp "$BIN/walle" "$OUT/Contents/Resources/walle"
# App icon from the mascot. Cosmetic: if it can't be made, the app still works (generic icon).
ICON_KEY=""
if swift scripts/make-icon.swift assets/walle.svg "$OUT/Contents/Resources/AppIcon.icns" >/dev/null 2>&1; then
  ICON_KEY="<key>CFBundleIconFile</key><string>AppIcon</string>"
fi
cat > "$OUT/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>walle</string>
  <key>CFBundleDisplayName</key><string>walle</string>
  <key>CFBundleIdentifier</key><string>ai.walle.bar</string>
  <key>CFBundleExecutable</key><string>WalleBar</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  ${ICON_KEY}
  <key>NSHumanReadableCopyright</key><string>MIT</string>
</dict></plist>
PLIST
codesign --force --deep --sign - "$OUT" >/dev/null 2>&1 || true
echo "$(cd "$(dirname "$OUT")" && pwd)/$(basename "$OUT")"   # absolute: callers run elsewhere
