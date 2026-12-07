#!/bin/bash
# Makes the macOS download: ../dist/VPN-Hub-<version>-mac.dmg (no VPN details inside).
set -e
cd "$(dirname "$0")"
./build.sh --dist
VERSION=$(cat ../VERSION)
DIST="$(cd .. && pwd)/dist"
STAGE=$(mktemp -d)
cp -R "$DIST/VPN Hub.app" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
cat > "$STAGE/README.txt" <<TXT
VPN Hub $VERSION for macOS (14 Sonoma or newer)

1. Drag "VPN Hub" onto Applications.
2. First open: this build isn't signed by Apple yet, so right-click VPN Hub → Open → Open.
   (Or System Settings → Privacy & Security → "Open Anyway".) You only do this once.
3. The setup window installs the VPN apps you need and adds your connections.
   Teammates can send you .vpnhub profiles: double-click one to import it.

VPN Hub never stores passwords: it asks for them when you connect.
TXT
OUT="$DIST/VPN-Hub-$VERSION-mac.dmg"
rm -f "$OUT"
hdiutil create -volname "VPN Hub $VERSION" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$OUT" >/dev/null
rm -rf "$STAGE"
echo "Packaged: $OUT ($(du -h "$OUT" | cut -f1))"
