#!/bin/zsh
# Builds the iPhone app for a device and installs it over the network with devicectl. Free provisioning expires after
# 7 days, so run this with every ship, and again after a quiet week.
#   LGTM_TEAM_ID    the Apple ID team to sign with, default the personal team CKR7YSMTB9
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
LGTM_TEAM_ID="${LGTM_TEAM_ID:-CKR7YSMTB9}"
# A build for the phone itself, not a generic one, is what registers it with a free team.
LIST=$(mktemp)
trap 'rm -f "$LIST"' EXIT
xcrun devicectl list devices --quiet --json-output "$LIST" >/dev/null
read -r DEVICE UDID <<<"$(python3 -I -c '
import json, sys
wanted = sys.argv[2]
for d in json.load(open(sys.argv[1]))["result"]["devices"]:
    hardware = d.get("hardwareProperties", {})
    names = {d["identifier"], hardware.get("udid"), d.get("deviceProperties", {}).get("name")}
    if hardware.get("reality") == "physical" and hardware.get("deviceType") == "iPhone" and (not wanted or wanted in names):
        print(d["identifier"], hardware["udid"])
        break
' "$LIST" "${LGTM_DEVICE:-}")"
[ -n "${DEVICE:-}" ] || { echo "No paired iPhone found; connect it once by cable, or set LGTM_DEVICE" >&2; exit 1; }
xcodebuild -project iOS/LGTMPhone.xcodeproj -scheme LGTMPhone -configuration Release -destination "id=$UDID" \
  -derivedDataPath "$DERIVED" -allowProvisioningUpdates -allowProvisioningDeviceRegistration -quiet \
  DEVELOPMENT_TEAM="$LGTM_TEAM_ID" PRODUCT_BUNDLE_IDENTIFIER="${LGTM_BUNDLE_ID:-me.gcamp.lgtm.phone}" build
APP="$DERIVED/Build/Products/Release-iphoneos/LGTM.app"
xcrun devicectl device install app --device "$DEVICE" "$APP"
echo "Installed LGTM on $DEVICE"
