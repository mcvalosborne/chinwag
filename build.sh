#!/bin/zsh
# Build Chinwag.app and install it to ~/Applications.
set -e
cd "$(dirname "$0")"
APP=build/Chinwag.app
rm -rf build && mkdir -p $APP/Contents/MacOS $APP/Contents/Resources
# SpeexDSP's echo canceller (Vendor/speexdsp, BSD-3), compiled to object files Swift links with.
mkdir -p build/speex
for c in Vendor/speexdsp/src/*.c; do
  clang -c -O2 -arch "$(uname -m)" -mmacosx-version-min=14.0 -DFLOATING_POINT -DUSE_KISS_FFT -DEXPORT= \
    -IVendor/speexdsp/include -IVendor/speexdsp/include/speex -IVendor/speexdsp/src "$c" -o "build/speex/$(basename "$c" .c).o"
done
# Sources/Try.m catches Objective-C exceptions, which Swift cannot do itself.
clang -c -O2 -fobjc-arc -arch "$(uname -m)" -mmacosx-version-min=14.0 Sources/Try.m -o build/Try.o
swiftc -O Sources/*.swift build/speex/*.o build/Try.o -import-objc-header Vendor/speexdsp/bridge.h -Xcc -IVendor/speexdsp/include \
  -o $APP/Contents/MacOS/Chinwag \
  -target "$(uname -m)-apple-macos14" \
  -framework AppKit -framework AVFoundation -framework EventKit -framework Carbon -framework SwiftUI

# App icon: rendered from SwiftUI once, then committed as Resources/AppIcon.icns
if [ ! -f Resources/AppIcon.icns ]; then
  mkdir -p Resources build/AppIcon.iconset
  $APP/Contents/MacOS/Chinwag --make-icon build/icon-1024.png
  for s in 16 32 128 256 512; do
    sips -z $s $s build/icon-1024.png --out build/AppIcon.iconset/icon_${s}x${s}.png >/dev/null
    sips -z $((s*2)) $((s*2)) build/icon-1024.png --out build/AppIcon.iconset/icon_${s}x${s}@2x.png >/dev/null
  done
  iconutil -c icns build/AppIcon.iconset -o Resources/AppIcon.icns
fi
cp Resources/AppIcon.icns $APP/Contents/Resources/

# Icon for AI apps (sent in the MCP handshake) and the Claude Desktop extension (Chinwag.mcpb,
# kept in Resources for Settings → Connect an AI and attached to each release).
VERSION=0.10.6
ICONS=build/icons.iconset && iconutil -c iconset Resources/AppIcon.icns -o $ICONS
cp $ICONS/icon_128x128.png $APP/Contents/Resources/mcp-icon.png
rm -rf build/mcpb && cp -R mcpb build/mcpb && cp $ICONS/icon_512x512.png build/mcpb/icon.png
sed -i '' "s/\"VERSION\"/\"$VERSION\"/" build/mcpb/manifest.json
(cd build/mcpb && rm -f ../Chinwag.mcpb && zip -qrX ../Chinwag.mcpb manifest.json icon.png server)
cp build/Chinwag.mcpb $APP/Contents/Resources/

cat > $APP/Contents/Info.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.mcval.chinwag</string>
  <key>CFBundleName</key><string>Chinwag</string>
  <key>CFBundleDisplayName</key><string>Chinwag</string>
  <key>CFBundleExecutable</key><string>Chinwag</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleURLTypes</key><array><dict>
    <key>CFBundleURLName</key><string>com.mcval.chinwag</string>
    <key>CFBundleURLSchemes</key><array><string>chinwag</string></array>
  </dict></array>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSAudioCaptureUsageDescription</key><string>Chinwag records the computer's audio during a call you choose to record, to transcribe the other side locally.</string>
  <key>NSCalendarsFullAccessUsageDescription</key><string>Chinwag names your recorded calls after the calendar event happening at the time. It only reads event titles, on this Mac.</string>
  <key>NSMicrophoneUsageDescription</key><string>Chinwag records your voice to transcribe it locally.</string>
</dict></plist>
PLIST
# Sign with a Developer ID if this Mac has one: macOS then keeps the Microphone/Accessibility
# permissions across rebuilds. Falls back to ad-hoc (permissions must be re-granted after each build).
IDENTITY=$(security find-identity -v -p codesigning | grep -m1 -o '"Developer ID Application[^"]*"\|"Apple Development[^"]*"' | tr -d '"' || true)
if [ -n "$IDENTITY" ]; then codesign --force --deep -s "$IDENTITY" $APP; else codesign --force --deep -s - $APP; fi
[ "$1" = "--no-install" ] && { echo "Built $APP"; exit 0; }
mkdir -p ~/Applications
rm -rf ~/Applications/Chinwag.app && cp -R $APP ~/Applications/
echo "Installed ~/Applications/Chinwag.app"
