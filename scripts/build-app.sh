#!/bin/zsh
# Builds the app into ./build and installs it in ~/Applications, named after Info.plist's CFBundleName, with the
# `lgtm` CLI inside it linked from ~/.local/bin.
set -euo pipefail
cd "$(dirname "$0")/.."
NAME=$(/usr/libexec/PlistBuddy -c "Print :CFBundleName" Resources/Info.plist)
EXECUTABLE=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" Resources/Info.plist)
swift build -c release
BIN=$(swift build -c release --show-bin-path)
APP="build/$NAME.app"
rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources"
cp Resources/Info.plist "$APP/Contents/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
cp "$BIN/PRDesk" "$APP/Contents/MacOS/$EXECUTABLE"
# Not in MacOS: on a case-insensitive disk Contents/MacOS/lgtm is the app's own LGTM executable.
cp "$BIN/lgtm" "$APP/Contents/Helpers/lgtm"
# Bundle.module looks in Bundle.main.resourceURL, i.e. Contents/Resources.
cp -R "$BIN/PRDesk_PRDesk.bundle" "$APP/Contents/Resources/"
find "$APP/Contents/Resources/PRDesk_PRDesk.bundle" -name diff.html | grep -q . || { echo "diff.html missing from the resource bundle" >&2; exit 1; }
# A stable identity keeps macOS permissions (notifications, badge) across rebuilds; ad-hoc resets them.
IDENTITY="${LGTM_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development: .*\)"/\1/p' | head -1)}"
if [ -z "$IDENTITY" ]; then
  echo "warning: no Apple Development certificate found, signing ad-hoc (macOS may reset LGTM's permissions)" >&2
  IDENTITY=-
fi
# The CLI is signed on its own first: signing the bundle doesn't sign nested executables.
codesign --force --sign "$IDENTITY" "$APP/Contents/Helpers/lgtm"
codesign --force --sign "$IDENTITY" "$APP"
# The app was called PRDesk before; drop that bundle so only one copy launches.
rm -rf build/PRDesk.app ~/Applications/PRDesk.app
mkdir -p ~/Applications && rm -rf ~/Applications/"$NAME.app" && cp -R "$APP" ~/Applications/
mkdir -p ~/.local/bin && ln -sfn ~/Applications/"$NAME.app/Contents/Helpers/lgtm" ~/.local/bin/lgtm
echo "Installed ~/Applications/$NAME.app and ~/.local/bin/lgtm"
