#!/bin/zsh
# Builds Tandem and assembles $BOOP_APP_DIR/Tandem.app (default ~/Applications; ad-hoc signed). The bundle records the repo root
# (Info.plist BoopRoot) so the installed app finds agent/, voice/ and the venvs. Run scripts/setup.sh first.
set -e
cd "$(dirname "$0")"
ROOT="$(cd ../.. && pwd)"
swift build -c release --disable-sandbox
APP="${BOOP_APP_DIR:-$HOME/Applications}/Tandem.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/Tandem "$APP/Contents/MacOS/Tandem"
for b in .build/release/*.bundle(N); do cp -R "$b" "$APP/Contents/Resources/"; done
[ -f .build/release/mlx.metallib ] && cp .build/release/mlx.metallib "$APP/Contents/MacOS/" || true
[ -f "$ROOT/config/model_catalog.json" ] && cp "$ROOT/config/model_catalog.json" "$APP/Contents/Resources/model_catalog.json" || true
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns" || true
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.abhay.tandem</string>
  <key>CFBundleName</key><string>Tandem</string>
  <key>CFBundleDisplayName</key><string>Tandem</string>
  <key>CFBundleExecutable</key><string>Tandem</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>BoopRoot</key><string>@ROOT@</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Tandem listens for your wake phrase and your voice commands. Audio is processed on this Mac.</string>
  <key>NSContactsUsageDescription</key><string>Boop looks up people in your contacts when you ask it to call or message them.</string>
  <key>NSCalendarsFullAccessUsageDescription</key><string>Boop reads your calendar to tell you what is coming up.</string>
  <key>NSRemindersFullAccessUsageDescription</key><string>Boop reads and adds reminders when you ask.</string>
  <key>NSAppleEventsUsageDescription</key><string>Boop controls apps like Messages, Mail and Notes when you ask it to.</string>
  <key>NSDesktopFolderUsageDescription</key><string>Boop indexes your files so you can find them by voice.</string>
  <key>NSDocumentsFolderUsageDescription</key><string>Boop indexes your files so you can find them by voice.</string>
  <key>NSDownloadsFolderUsageDescription</key><string>Boop indexes your files so you can find them by voice.</string>
</dict></plist>
PLIST
/usr/bin/sed -i '' "s#@ROOT@#$ROOT#" "$APP/Contents/Info.plist"
codesign --force --deep --sign - "$APP"
echo "installed $APP"
