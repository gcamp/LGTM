#!/bin/zsh
# Builds the iPhone app for a device and installs it over the network with devicectl. Free provisioning expires after
# 7 days, so run this with every ship, and again after a quiet week.
#   LGTM_TEAM_ID    your Apple ID's team id (Xcode › Settings › Accounts), required
#   LGTM_BUNDLE_ID  an app id nobody else registered, default me.gcamp.lgtm.phone
#   LGTM_DEVICE     devicectl's identifier or name for the iPhone, default the first paired iPhone
#   --simulator     only builds for the iOS Simulator, to check it compiles
set -euo pipefail
cd "$(dirname "$0")/.."
command -v xcodegen >/dev/null || { echo "xcodegen is missing: brew install xcodegen" >&2; exit 1; }
(cd iOS && xcodegen generate --quiet)
DERIVED=build/ios
if [ "${1:-}" = "--simulator" ]; then
  xcodebuild -project iOS/LGTMPhone.xcodeproj -scheme LGTMPhone -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath "$DERIVED" -quiet build
  echo "Built for the iOS Simulator"
  exit 0
fi
: "${LGTM_TEAM_ID:?Set LGTM_TEAM_ID to your Apple ID's team id (Xcode › Settings › Accounts)}"
xcodebuild -project iOS/LGTMPhone.xcodeproj -scheme LGTMPhone -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath "$DERIVED" -allowProvisioningUpdates -quiet \
  DEVELOPMENT_TEAM="$LGTM_TEAM_ID" PRODUCT_BUNDLE_IDENTIFIER="${LGTM_BUNDLE_ID:-me.gcamp.lgtm.phone}" build
APP="$DERIVED/Build/Products/Release-iphoneos/LGTM.app"
DEVICE="${LGTM_DEVICE:-}"
if [ -z "$DEVICE" ]; then
  LIST=$(mktemp)
  trap 'rm -f "$LIST"' EXIT
  xcrun devicectl list devices --quiet --json-output "$LIST" >/dev/null
  DEVICE=$(python3 -I -c '
import json, sys
devices = json.load(open(sys.argv[1]))["result"]["devices"]
phones = [d for d in devices if d.get("hardwareProperties", {}).get("deviceType") == "iPhone"]
print(phones[0]["identifier"] if phones else "")
' "$LIST")
  [ -n "$DEVICE" ] || { echo "No paired iPhone found; pair it in Xcode › Devices once, or set LGTM_DEVICE" >&2; exit 1; }
fi
xcrun devicectl device install app --device "$DEVICE" "$APP"
echo "Installed LGTM on $DEVICE"
