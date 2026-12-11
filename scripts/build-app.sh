#!/bin/zsh
# Builds PRDesk.app into ./build and installs it in ~/Applications.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release
BIN=$(swift build -c release --show-bin-path)
APP=build/PRDesk.app
rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Resources/Info.plist "$APP/Contents/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
cp "$BIN/PRDesk" "$APP/Contents/MacOS/"
# Bundle.module looks in Bundle.main.resourceURL, i.e. Contents/Resources.
cp -R "$BIN/PRDesk_PRDesk.bundle" "$APP/Contents/Resources/"
find "$APP/Contents/Resources/PRDesk_PRDesk.bundle" -name diff.html | grep -q . || { echo "diff.html missing from the resource bundle" >&2; exit 1; }
codesign --force --sign - "$APP"
mkdir -p ~/Applications && rm -rf ~/Applications/PRDesk.app && cp -R "$APP" ~/Applications/
echo "Installed ~/Applications/PRDesk.app"
