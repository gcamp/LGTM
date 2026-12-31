#!/bin/zsh
# Links the local-pr skill into ~/.claude/skills so every Claude Code session picks it up.
#   -h, --help  prints this
set -euo pipefail
help() { awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$ZSH_ARGZERO"; }
case "${1:-}" in
  "") ;;
  -h|--help) help; exit 0 ;;
  *) echo "Unknown option $1. See $0 --help" >&2; exit 2 ;;
esac
SOURCE="$(cd "$(dirname "$0")/.." && pwd)/claude/local-pr"
mkdir -p ~/.claude/skills
ln -sfn "$SOURCE" ~/.claude/skills/local-pr
echo "Linked ~/.claude/skills/local-pr -> $SOURCE"
