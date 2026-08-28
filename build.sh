#!/bin/bash
# Build QuickAssist.app from main.swift
set -euo pipefail
cd "$(dirname "$0")"

APP=QuickAssist.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"

swiftc -O main.swift -o "$APP/Contents/MacOS/QuickAssist" \
  -framework Cocoa -framework Carbon

# Sign with the stable self-signed cert (see setup-signing.sh) so macOS privacy
# permissions (Screen Recording) survive rebuilds. Falls back to ad-hoc.
if security find-identity -v -p codesigning | grep -q "QuickAssist Dev Signing"; then
  codesign --force --sign "QuickAssist Dev Signing" "$APP"
else
  codesign --force --sign - "$APP"
fi

echo "Built $PWD/$APP"
echo "Run with:  open $PWD/$APP"
