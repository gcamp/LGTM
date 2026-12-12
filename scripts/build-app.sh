#!/bin/zsh
# Builds the app into ./build and installs it in ~/Applications, named after Info.plist's CFBundleName.
set -euo pipefail
cd "$(dirname "$0")/.."
NAME=$(/usr/libexec/PlistBuddy -c "Print :CFBundleName" Resources/Info.plist)
EXECUTABLE=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" Resources/Info.plist)
swift build -c release
BIN=$(swift build -c release --show-bin-path)
APP="build/$NAME.app"
rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Resources/Info.plist "$APP/Contents/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
cp "$BIN/PRDesk" "$APP/Contents/MacOS/$EXECUTABLE"
# Bundle.module looks in Bundle.main.resourceURL, i.e. Contents/Resources.
cp -R "$BIN/PRDesk_PRDesk.bundle" "$APP/Contents/Resources/"
find "$APP/Contents/Resources/PRDesk_PRDesk.bundle" -name diff.html | grep -q . || { echo "diff.html missing from the resource bundle" >&2; exit 1; }
# A stable identity keeps macOS permissions (notifications, badge) across rebuilds; ad-hoc resets them.
IDENTITY="${LGTM_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development: .*\)"/\1/p' | head -1)}"
if [ -n "$IDENTITY" ]; then
  codesign --force --sign "$IDENTITY" "$APP"
else
  echo "warning: no Apple Development certificate found, signing ad-hoc (macOS may reset LGTM's permissions)" >&2
  codesign --force --sign - "$APP"
fi
# The app was called PRDesk before; drop that bundle so only one copy launches.
rm -rf build/PRDesk.app ~/Applications/PRDesk.app
mkdir -p ~/Applications && rm -rf ~/Applications/"$NAME.app" && cp -R "$APP" ~/Applications/
echo "Installed ~/Applications/$NAME.app"
