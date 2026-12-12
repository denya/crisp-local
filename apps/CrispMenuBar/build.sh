#!/bin/sh
# Builds Crisp.app — native Apple Silicon SwiftUI menu bar app for Crisp Local.
set -eu
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$DIR/../.." && pwd)
APP="$ROOT/Crisp.app"
BIN="$APP/Contents/MacOS/Crisp"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "Compiling Crisp.app (arm64 SwiftUI + CoreAudio)..."
mkdir -p /tmp/crisp-swift-cache
make -s -C "$ROOT/audio/live-mic" .build/crisp-mic-alias
"$ROOT/audio/live-speaker/speaker-alias" build
swiftc -O -warnings-as-errors -parse-as-library \
  -module-cache-path /tmp/crisp-swift-cache \
  -target arm64-apple-macosx14.2 \
  -framework AppKit \
  -framework SwiftUI \
  -framework CoreAudio \
  -framework Combine \
  -framework AVFoundation \
  -framework AudioToolbox \
  -framework Accelerate \
  "$DIR"/Sources/*.swift \
  -o "$BIN"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>Crisp</string>
  <key>CFBundleIdentifier</key><string>app.crisp-local.menubar</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>Crisp Local</string>
  <key>CFBundleDisplayName</key><string>Crisp Local</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.2</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Crisp opens Terminal to install the BlackHole driver when you click Install in Settings.</string>
  <key>NSMicrophoneUsageDescription</key><string>Crisp Local processes your selected physical microphone locally on this Mac to remove background noise for your virtual Crisp Microphone.</string>
  <key>CrispRepoRoot</key><string>$ROOT</string>
</dict>
</plist>
EOF

plutil -lint "$APP/Contents/Info.plist"
codesign --force --deep --sign - "$APP"
codesign --verify --strict "$APP"
echo "Built $APP successfully."
