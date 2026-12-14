#!/bin/bash
# Builds ShotPolish.app into ./build (Xcode or Command Line Tools).
set -euo pipefail
cd "$(dirname "$0")"

if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

swift build -c release

APP="build/ShotPolish.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/ShotPolish "$APP/Contents/MacOS/ShotPolish"
cp Resources/Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"   # regenerate with: swift scripts/make-icon.swift
# A stable identity keeps the Screen Recording grant across rebuilds (create it once: scripts/make-cert.sh).
IDENTITY=-
if security find-identity -p codesigning | grep -q '"ShotPolish Dev"'; then IDENTITY="ShotPolish Dev"; fi
codesign --force --sign "$IDENTITY" "$APP"

echo "Built $APP  ->  run with: open $APP"
if [ "$IDENTITY" = - ]; then
    echo "Ad-hoc signature changes every build: if captures show only wallpaper, run"
    echo "  tccutil reset ScreenCapture com.abinsabu.shotpolish   and grant permission again."
    echo "Run scripts/make-cert.sh once to keep the permission across rebuilds."
fi
