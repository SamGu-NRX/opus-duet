#!/bin/bash
# Builds a release Duet.app into dist/ and zips it. Signs with $DUET_SIGN_IDENTITY when set,
# otherwise ad hoc. A stable identity keeps macOS's audio-capture permission across updates.
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="${DUET_VERSION:-$(git describe --tags --always 2>/dev/null | sed 's/^v//')}"
APP=dist/Duet.app

swift build -c release --product Duet
swift build -c release --product duetctl
rm -rf dist && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Duet "$APP/Contents/MacOS/Duet"
cp .build/release/duetctl dist/duetctl

ICONSET=$(mktemp -d)/Duet.iconset
swift scripts/make-icon.swift "$ICONSET"
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/Duet.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.samgu.opusduet</string>
  <key>CFBundleName</key><string>Duet</string>
  <key>CFBundleDisplayName</key><string>Duet</string>
  <key>CFBundleExecutable</key><string>Duet</string>
  <key>CFBundleIconFile</key><string>Duet</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAudioCaptureUsageDescription</key><string>Duet plays what this Mac plays on your friends' Macs, in sync, and softens it while someone dictates.</string>
  <key>NSLocalNetworkUsageDescription</key><string>Duet finds your friends' Macs nearby and streams audio to them.</string>
  <key>NSBonjourServices</key><array><string>_opusduet._udp</string></array>
</dict>
</plist>
PLIST

IDENTITY="${DUET_SIGN_IDENTITY:--}"
codesign --force --options runtime --timestamp=none --sign "$IDENTITY" dist/duetctl
codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$APP"
codesign --verify --strict "$APP"
(cd dist && ditto -c -k --keepParent Duet.app Duet.zip)
echo "built $APP ($VERSION), signed with: $IDENTITY"
