#!/bin/zsh
# Builds Margin.app next to this script.
set -e
cd "$(dirname "$0")"
APP=Margin.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Margin</string>
  <key>CFBundleDisplayName</key><string>Margin</string>
  <key>CFBundleIdentifier</key><string>com.mwabi.margin</string>
  <key>CFBundleExecutable</key><string>Margin</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.1</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Margin reads the name of the PDF or web page you're reading so each note is labelled with its source.</string>
  <key>NSMicrophoneUsageDescription</key><string>Margin records your voice notes so they can be transcribed into your reading notes.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Margin turns your voice notes into text, on your Mac where possible.</string>
  <key>NSServices</key>
  <array>
    <dict>
      <key>NSMenuItem</key><dict><key>default</key><string>Add to Margin</string></dict>
      <key>NSMessage</key><string>addToMargin</string>
      <key>NSPortName</key><string>Margin</string>
      <key>NSSendTypes</key><array><string>public.utf8-plain-text</string><string>NSStringPboardType</string></array>
      <key>NSRequiredContext</key><dict/>
    </dict>
  </array>
</dict>
</plist>
PLIST

swiftc -O -swift-version 5 -target arm64-apple-macos14.0 \
  Sources/main.swift -o "$APP/Contents/MacOS/Margin" \
  -framework Cocoa -framework Carbon -framework SwiftUI -framework Speech -framework AVFoundation

codesign --force --sign - --identifier com.mwabi.margin "$APP"
# Install to ~/Applications so macOS registers the Services menu item and the permission stays put
mkdir -p ~/Applications
pkill -x Margin 2>/dev/null || true
rm -rf ~/Applications/Margin.app
cp -R "$APP" ~/Applications/
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f ~/Applications/Margin.app
/System/Library/CoreServices/pbs -update
echo "Installed ~/Applications/Margin.app"
