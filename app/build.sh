#!/bin/bash
# Build CapsBlink.app. No Xcode project: swiftc plus a hand-written bundle is
# all a menu bar app needs, and it keeps the whole thing readable.
set -euo pipefail
cd "$(dirname "$0")"
APP="${1:-$HOME/Applications/CapsBlink.app}"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

swiftc -O -parse-as-library -o "$APP/Contents/MacOS/CapsBlink" CapsBlinkApp.swift \
    -framework SwiftUI -framework AppKit -framework ServiceManagement

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>CapsBlink</string>
  <key>CFBundleDisplayName</key><string>CapsBlink</string>
  <key>CFBundleIdentifier</key><string>local.capsblink</string>
  <key>CFBundleExecutable</key><string>CapsBlink</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP" 2>/dev/null || true
echo "built: $APP"
