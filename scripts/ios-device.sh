#!/bin/zsh
# Prints the UDID of $LGTM_DEVICE (devicectl's identifier, UDID or name), or of the first paired iPhone.
#   -h, --help  prints this
set -euo pipefail
help() { awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$ZSH_ARGZERO"; }
case "${1:-}" in
  "") ;;
  -h|--help) help; exit 0 ;;
  *) echo "Unknown option $1. See $0 --help" >&2; exit 2 ;;
esac
LIST=$(mktemp)
trap 'rm -f "$LIST"' EXIT
xcrun devicectl list devices --quiet --timeout 30 --json-output "$LIST" >/dev/null
python3 -I -c '
import json, sys
wanted = sys.argv[2]
for d in json.load(open(sys.argv[1]))["result"]["devices"]:
    hardware = d.get("hardwareProperties", {})
    names = {d["identifier"], hardware.get("udid"), d.get("deviceProperties", {}).get("name")}
    if hardware.get("reality") == "physical" and hardware.get("deviceType") == "iPhone" and (not wanted or wanted in names):
        print(hardware["udid"])
        break
else:
    sys.exit("No paired iPhone found; connect it once by cable, or set LGTM_DEVICE")
' "$LIST" "${LGTM_DEVICE:-}"
