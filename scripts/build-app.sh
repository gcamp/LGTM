#!/bin/zsh
# Builds the app into ./build and installs it in ~/Applications, named after Info.plist's CFBundleName, and the
# `lgtm` CLI in ~/.local/bin.
#   LGTM_SIGN_IDENTITY  the certificate to sign with, default the first Apple Development one
#   -h, --help          prints this
set -euo pipefail
help() { awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$ZSH_ARGZERO"; }
case "${1:-}" in
  "") ;;
  -h|--help) help; exit 0 ;;
  *) echo "Unknown option $1. See $0 --help" >&2; exit 2 ;;
esac
cd "$(dirname "$0")/.."
NAME=$(/usr/libexec/PlistBuddy -c "Print :CFBundleName" Resources/Info.plist)
EXECUTABLE=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" Resources/Info.plist)
swift build -c release
BIN=$(swift build -c release --show-bin-path)
APP="build/$NAME.app"
rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Resources/Info.plist "$APP/Contents/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
cp "$BIN/LGTMApp" "$APP/Contents/MacOS/$EXECUTABLE"
# Bundle.module looks in Bundle.main.resourceURL, i.e. Contents/Resources.
cp -R "$BIN/LGTM_LGTMApp.bundle" "$APP/Contents/Resources/"
find "$APP/Contents/Resources/LGTM_LGTMApp.bundle" -name diff.html | grep -q . || { echo "diff.html missing from the resource bundle" >&2; exit 1; }
# What PhoneRenewal runs.
cp scripts/renew-ios.sh scripts/ios-device.sh "$APP/Contents/Resources/"
# A stable identity keeps macOS permissions (notifications, badge) across rebuilds; ad-hoc resets them.
IDENTITY="${LGTM_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development: .*\)"/\1/p' | head -1)}"
if [ -z "$IDENTITY" ]; then
  echo "warning: no Apple Development certificate found, signing ad-hoc (macOS may reset LGTM's permissions)" >&2
  IDENTITY=-
fi
codesign --force --sign "$IDENTITY" "$APP"
mkdir -p ~/Applications && rm -rf ~/Applications/"$NAME.app" && cp -R "$APP" ~/Applications/
# A copy, not a link into the app: executing it from inside the installed bundle can hang at launch.
mkdir -p ~/.local/bin && rm -f ~/.local/bin/lgtm && cp "$BIN/lgtm" ~/.local/bin/lgtm
codesign --force --sign "$IDENTITY" ~/.local/bin/lgtm
echo "Installed ~/Applications/$NAME.app and ~/.local/bin/lgtm"
