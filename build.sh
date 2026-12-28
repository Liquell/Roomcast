#!/bin/bash
# ./build.sh            test build in this folder, separate from the installed app
# ./build.sh --install  release build in /Applications
set -euo pipefail
# The identifiers keep the original name, HK Stereo, so existing settings are preserved.
cd "$(dirname "$0")"
VERSION="1.4"
if [ "${1:-}" = "--install" ]; then NAME="Roomcast"; ID="local.hkstereo"; else NAME="Roomcast Test"; ID="local.hkstereo.dev"; fi
APP="$NAME.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp AppIcon.icns "$APP/Contents/Resources/"
swiftc -O -wmo -enforce-exclusivity=unchecked -parse-as-library -target "$(uname -m)-apple-macosx15.0" \
  Sources/*.swift -o "$APP/Contents/MacOS/Roomcast"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleDevelopmentRegion</key><string>en</string>
<key>CFBundleName</key><string>$NAME</string>
<key>CFBundleIdentifier</key><string>$ID</string>
<key>CFBundleExecutable</key><string>Roomcast</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSAudioCaptureUsageDescription</key><string>Roomcast captures system audio to play it on several speakers.</string>
<key>NSMicrophoneUsageDescription</key><string>Roomcast uses the microphone to play your voice on the speakers and measure their delay and volume.</string>
</dict></plist>
PLIST
plutil -lint -s "$APP/Contents/Info.plist"
codesign --force --sign - "$APP" 2>/dev/null
codesign --verify "$APP"
if [ "${1:-}" = "--install" ]; then
  pkill -TERM -f "/Applications/$APP/" && sleep 1 || true
  rm -rf "/Applications/$APP"
  mv "$APP" "/Applications/$APP"
  echo "Installed: /Applications/$APP"
else
  echo "Done: $PWD/$APP"
fi
