#!/bin/bash
# Installs the latest Duet release into /Applications (or ~/Applications) and opens it.
set -euo pipefail
URL="https://github.com/SamGu-NRX/opus-duet/releases/latest/download/Duet.zip"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

echo "Downloading Duet..."
curl -fsSL "$URL" -o "$tmp/Duet.zip"
ditto -x -k "$tmp/Duet.zip" "$tmp"

dest=/Applications
[ -w "$dest" ] || { dest="$HOME/Applications"; mkdir -p "$dest"; }
osascript -e 'tell application id "com.samgu.opusduet" to quit' >/dev/null 2>&1 || true
sleep 1
rm -rf "$dest/Duet.app"
ditto "$tmp/Duet.app" "$dest/Duet.app"
xattr -dr com.apple.quarantine "$dest/Duet.app" 2>/dev/null || true
open "$dest/Duet.app"
echo "Duet is in $dest and running. Look for its icon in the menu bar."
