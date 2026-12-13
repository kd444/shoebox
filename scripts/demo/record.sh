#!/bin/bash
# Records the demo tour: builds a separate demo copy of the app (its own settings), makes the
# sample pictures, runs the tour; the app saves pictures of its own window (no screen recording).
# Usage: scripts/demo/record.sh <work folder>      Output: docs/demo.gif, docs/demo.mp4
set -euo pipefail
REPO="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$1"; mkdir -p "$WORK"; rm -rf "$WORK/frames"; mkdir -p "$WORK/frames"
"$REPO/scripts/build-app.sh" >/dev/null
APP="$WORK/Shoebox.app"; rm -rf "$APP"; cp -R "$REPO/build/Shoebox.app" "$APP"
/usr/libexec/PlistBuddy -c "Set CFBundleIdentifier io.github.kd444.shoebox.demo" "$APP/Contents/Info.plist"
codesign --force -s - "$APP" 2>/dev/null
defaults delete io.github.kd444.shoebox.demo 2>/dev/null || true
swiftc -O "$REPO/scripts/demo/make-assets.swift" -o "$WORK/make-assets"
"$WORK/make-assets" "$WORK/demo"

SHOEBOX_DEMO="$WORK/demo" SHOEBOX_DEMO_TOUR=1 SHOEBOX_DEMO_FRAMES="$WORK/frames" "$APP/Contents/MacOS/Shoebox" >/dev/null 2>&1
echo "Captured $(ls "$WORK/frames" | wc -l | tr -d ' ') frames"
