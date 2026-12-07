#!/bin/bash
# Builds VPN Hub for macOS. Details live in vpns.json (seeded from vpns.default.json).
#   ./build.sh          your own copy: ~/Applications/VPN Hub.app, seeded with ../vpns.private.json if present
#   ./build.sh --dist   a copy to hand out: ../dist/VPN Hub.app, no VPNs inside, ad-hoc signed
#                       (UNIVERSAL=1 also builds for Intel; the release workflow sets it)
set -e
cd "$(dirname "$0")"
DIST=0; [ "${1:-}" = "--dist" ] && DIST=1
VERSION=$(cat ../VERSION 2>/dev/null || echo 3.1.0)
BUILD=$(git rev-list --count HEAD 2>/dev/null || echo 1)
if [ $DIST = 1 ]; then APP="$(cd .. && pwd)/dist/VPN Hub.app"; rm -rf "$APP"; else APP="$HOME/Applications/VPN Hub.app"; fi
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
SOURCES="main.swift model.swift store.swift live.swift runner.swift map.swift landmask.swift probes.swift extras.swift setup.swift"
if [ $DIST = 1 ] && [ "${UNIVERSAL:-0}" = 1 ]; then
  # Release builds (CI): one binary for Apple silicon and Intel Macs.
  BIN=$(mktemp -d)
  for ARCH in arm64 x86_64; do
    swiftc -parse-as-library -O -target $ARCH-apple-macos14 $SOURCES -o "$BIN/$ARCH"
  done
  lipo -create "$BIN/arm64" "$BIN/x86_64" -output "$APP/Contents/MacOS/VPN Hub"
  rm -rf "$BIN"
else
  swiftc -parse-as-library -O $SOURCES -o "$APP/Contents/MacOS/VPN Hub"
fi
# Real data (gitignored, repo root) wins over the sanitized example.
SEED=../shared/vpns.example.json; [ -f ../vpns.private.json ] && SEED=../vpns.private.json
if [ $DIST = 1 ]; then echo "[]" > "$APP/Contents/Resources/vpns.default.json"   # users add their own (setup window)
else cp "$SEED" "$APP/Contents/Resources/vpns.default.json"; fi
# The connection engine and the shared templates travel inside the app.
cp vpnctl "$APP/Contents/Resources/vpnctl"; chmod +x "$APP/Contents/Resources/vpnctl"
cp ../shared/templates.json "$APP/Contents/Resources/templates.json"

# app icon
TMP=$(mktemp -d)
swiftc -O icon.swift -o "$TMP/mkicon" && "$TMP/mkicon" "$TMP/icon.png"
mkdir -p "$TMP/AppIcon.iconset"
for s in 16 32 128 256 512; do
  sips -z $s $s "$TMP/icon.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) "$TMP/icon.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$TMP/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
cp "$TMP/icon.png" ../icon-preview.png
rm -rf "$TMP"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>VPN Hub</string>
  <key>CFBundleDisplayName</key><string>VPN Hub</string>
  <key>CFBundleExecutable</key><string>VPN Hub</string>
  <key>CFBundleIdentifier</key><string>com.rohalabs.vpnhub</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>VPN Hub clicks through GlobalProtect for you.</string>
  <key>CFBundleDocumentTypes</key><array><dict>
    <key>CFBundleTypeName</key><string>VPN Hub profile</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>LSHandlerRank</key><string>Owner</string>
    <key>CFBundleTypeExtensions</key><array><string>vpnhub</string></array>
  </dict></array>
  <key>CFBundleURLTypes</key><array><dict>
    <key>CFBundleURLName</key><string>com.rohalabs.vpnhub</string>
    <key>CFBundleURLSchemes</key><array><string>vpnhub</string></array>
  </dict></array>
</dict></plist>
PLIST
# Sign with the local "TermDeck Local" certificate when present, so macOS keeps
# permissions (Accessibility, notifications) across rebuilds. Falls back to ad hoc.
IDENTITY=""
[ $DIST = 0 ] && IDENTITY=$(security find-identity -p codesigning 2>/dev/null | awk '/"TermDeck Local"/ {print $2; exit}')
codesign --force --sign "${IDENTITY:--}" "$APP" >/dev/null 2>&1 || codesign --force --sign - "$APP" >/dev/null 2>&1 || true
[ $DIST = 0 ] && /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" >/dev/null 2>&1 || true
echo "Built: $APP (signed: ${IDENTITY:-ad hoc})"
