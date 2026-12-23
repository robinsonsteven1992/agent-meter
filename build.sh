#!/bin/sh
# Builds AgentMeter.app (Apple silicon + Intel, macOS 13+) into ~/Applications, or into the folder given
set -e
cd "$(dirname "$0")"
APP="${1:-$HOME/Applications}/AgentMeter.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$HOME/Library/Application Support/AgentMeter/providers"
TMP=$(mktemp -d)
for arch in arm64 x86_64; do
  swiftc -O -swift-version 5 -target "$arch-apple-macos13.0" main.swift settings.swift -o "$TMP/$arch"
done
lipo -create "$TMP/arm64" "$TMP/x86_64" -output "$APP/Contents/MacOS/AgentMeter"
rm -rf "$TMP"
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>AgentMeter</string>
  <key>CFBundleIdentifier</key><string>local.agentmeter</string>
  <key>CFBundleName</key><string>AgentMeter</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.2</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
</dict></plist>
EOF
codesign --force --sign - "$APP"
echo "Built $APP"
