#!/bin/zsh
# Links the local-pr skill into ~/.claude/skills so every Claude Code session picks it up.
set -euo pipefail
SOURCE="$(cd "$(dirname "$0")/.." && pwd)/claude/local-pr"
mkdir -p ~/.claude/skills
ln -sfn "$SOURCE" ~/.claude/skills/local-pr
echo "Linked ~/.claude/skills/local-pr -> $SOURCE"
