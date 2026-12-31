#!/bin/zsh
# Builds the iPhone app for a device and installs it over the network with devicectl. Free provisioning expires after
# 7 days; LGTM on the Mac renews it with renew-ios.sh.
#   LGTM_TEAM_ID    the Apple ID team to sign with, default the personal team CKR7YSMTB9
#   LGTM_BUNDLE_ID  an app id nobody else registered, default me.gcamp.lgtm.phone
#   LGTM_DEVICE     devicectl's identifier or name for the iPhone, default the first paired iPhone
#   --simulator     only builds for the iOS Simulator, to check it compiles
#   -h, --help      prints this
set -euo pipefail
help() { awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$ZSH_ARGZERO"; }
case "${1:-}" in
  ""|--simulator) ;;
  -h|--help) help; exit 0 ;;
  *) echo "Unknown option $1. See $0 --help" >&2; exit 2 ;;
esac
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
UDID=$(scripts/ios-device.sh)
# Xcode signs with its cached profile until that expires, so an app shipped on day 6 would last a day.
scripts/renew-ios.sh --mint || echo "warning: couldn't mint a new profile, signing with what Xcode has" >&2
xcodebuild -project iOS/LGTMPhone.xcodeproj -scheme LGTMPhone -configuration Release -destination "id=$UDID" \
  -derivedDataPath "$DERIVED" -allowProvisioningUpdates -allowProvisioningDeviceRegistration -quiet \
  DEVELOPMENT_TEAM="$LGTM_TEAM_ID" PRODUCT_BUNDLE_IDENTIFIER="${LGTM_BUNDLE_ID:-me.gcamp.lgtm.phone}" build
APP="$DERIVED/Build/Products/Release-iphoneos/LGTM.app"
xcrun devicectl device install app --device "$UDID" "$APP"
echo "Installed LGTM on $UDID"
