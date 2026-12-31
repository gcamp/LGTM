#!/bin/zsh
# Gives the iPhone app 7 more days without reinstalling it: mints a new free provisioning profile and installs only that.
# LGTM on the Mac runs this from its own bundle. Takes build-ios.sh's LGTM_TEAM_ID, LGTM_BUNDLE_ID and LGTM_DEVICE.
#   --if-older-than DAYS  does nothing while the phone's newest profile is younger
#   --mint                only refreshes Xcode's cached profile, leaving the phone alone
#   -h, --help            prints this
set -euo pipefail
help() { awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$ZSH_ARGZERO"; }
HERE="$(cd "$(dirname "$0")" && pwd)"
TEAM="${LGTM_TEAM_ID:-CKR7YSMTB9}"
BUNDLE="${LGTM_BUNDLE_ID:-me.gcamp.lgtm.phone}"
CACHE="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
MINT_ONLY=0
MIN_DAYS=0
while [ $# -gt 0 ]; do
  case "$1" in
    --mint) MINT_ONLY=1; shift ;;
    --if-older-than) MIN_DAYS="$2"; shift 2 ;;
    -h|--help) help; exit 0 ;;
    *) echo "Unknown option $1. See $0 --help" >&2; exit 2 ;;
  esac
done
command -v xcodegen >/dev/null || { echo "xcodegen is missing: brew install xcodegen" >&2; exit 1; }

WORK=$(mktemp -d)
MINTED=0
# Xcode only asks Apple for a new profile when it has none cached, so a failed mint has to put the old ones back.
finish() {
  if [ "$MINTED" = 0 ] && [ -d "$WORK/old" ]; then find "$WORK/old" -type f -exec mv -n {} "$CACHE/" \; ; fi
  rm -rf "$WORK"
}
trap finish EXIT
trap 'exit 1' INT TERM

# Paths of the cached profiles for this app and team.
cached_profiles() {
  [ -d "$CACHE" ] || return 0
  find "$CACHE" -name '*.mobileprovision' -type f | while IFS= read -r profile; do
    security cms -D -i "$profile" -o "$WORK/profile.plist" 2>/dev/null || continue
    app=$(plutil -extract Entitlements.application-identifier raw "$WORK/profile.plist" 2>/dev/null) || continue
    if [ "$app" = "$TEAM.$BUNDLE" ]; then echo "$profile"; fi
  done
}

if [ "$MINT_ONLY" = 0 ]; then
  DEVICE=$("$HERE/ios-device.sh")
  xcrun devicectl device profile list --device "$DEVICE" --type provisioning --timeout 60 --quiet \
    --json-output "$WORK/installed.json" >/dev/null
  AGE=$(python3 -I -c '
import datetime, json, sys
now = datetime.datetime.now(datetime.timezone.utc)
created = [datetime.datetime.fromisoformat(p["creationDate"])
           for p in json.load(open(sys.argv[1]))["result"]["provisioningProfiles"]
           if p["teamIdentifier"] == sys.argv[2] and p["name"].endswith(": " + sys.argv[3]) and not p["hasExpired"]]
print((now - max(created)).total_seconds() / 86400 if created else "none")
' "$WORK/installed.json" "$TEAM" "$BUNDLE")
  if [ "$AGE" != none ] && [ "$(( AGE < MIN_DAYS ))" = 1 ]; then
    printf 'The phone'\''s profile is %.1f days old, nothing to renew\n' "$AGE"
    exit 0
  fi
fi

# An empty app with LGTM's id is enough to have Xcode fetch its profile.
mkdir -p "$WORK/stub/src" "$WORK/old"
echo 'int main(void) { return 0; }' > "$WORK/stub/src/main.c"
cat > "$WORK/stub/project.yml" <<YML
name: Stub
options: { deploymentTarget: { iOS: "27.0" } }
targets:
  Stub:
    type: application
    platform: iOS
    sources: [src]
    info: { path: Info.plist }
    settings: { base: { PRODUCT_BUNDLE_IDENTIFIER: "$BUNDLE", DEVELOPMENT_TEAM: "$TEAM", CODE_SIGN_STYLE: Automatic } }
YML
(cd "$WORK/stub" && xcodegen generate --quiet)
cached_profiles | while IFS= read -r profile; do mv "$profile" "$WORK/old/"; done
xcodebuild -project "$WORK/stub/Stub.xcodeproj" -scheme Stub -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath "$WORK/derived" -allowProvisioningUpdates -quiet build >"$WORK/build.log" 2>&1 \
  || { grep -E 'error' "$WORK/build.log" >&2 || tail -20 "$WORK/build.log" >&2; exit 1; }
PROFILE=$(cached_profiles | head -1)
[ -n "$PROFILE" ] || { echo "Xcode built without fetching a profile for $BUNDLE" >&2; exit 1; }
MINTED=1
[ "$MINT_ONLY" = 0 ] || { echo "Minted a new profile for $BUNDLE"; exit 0; }

xcrun devicectl device profile install --device "$DEVICE" --timeout 60 --quiet "$PROFILE" >/dev/null
echo "Renewed LGTM on $DEVICE for 7 days"
