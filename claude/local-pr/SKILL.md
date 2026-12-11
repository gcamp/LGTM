---
name: local-pr
description: Use whenever you are about to open a draft pull request (`gh pr create --draft`, or a PR for a trial change, fix or experiment the user hasn't asked to publish). Instead of opening it, finish the work as a local branch registered for review in PRDesk. Also use when you receive a message whose text starts with "Review from PRDesk", including one PRDesk relays as a message from another session.
---

# Local PR for PRDesk

The user reviews trial changes locally in PRDesk instead of as GitHub drafts. Where you would open a draft PR, register the branch instead. Don't push and don't run `gh pr create`.

## Finishing a trial

1. Commit everything on your branch; the working tree must be clean. Never leave work on `main`.
2. Write the title and body **exactly as you would for the PR**, following the user's PR rules (title, body, size, voice).
3. Write the record with this script, filling in `TITLE` and `BODY`:

```bash
set -euo pipefail
WORKTREE=$(git rev-parse --show-toplevel)
REPO=$(cd "$(git rev-parse --path-format=absolute --git-common-dir)/.." && pwd)
BRANCH=$(git rev-parse --abbrev-ref HEAD)
BASE=origin/main   # the branch the PR would target
DRAFT_PR=          # number of the GitHub draft this branch already has, if any
DRAFT_REPO=$([ -n "$DRAFT_PR" ] && gh repo view --json nameWithOwner -q .nameWithOwner || true)
ID="$(basename "$REPO")-$(printf %s "$BRANCH" | tr -c 'A-Za-z0-9._-' '-')"
TITLE='…'
BODY=$(cat <<'MD'
…
MD
)
FILE=~/.prdesk/trials/$ID.json
mkdir -p ~/.prdesk/trials
NEW=$(jq -n --arg id "$ID" --arg repo "$REPO" --arg wt "$WORKTREE" --arg branch "$BRANCH" --arg base "$BASE" \
  --arg title "$TITLE" --arg body "$BODY" --arg session "${CLAUDE_CODE_SESSION_ID:-}" --arg pr "$DRAFT_PR" \
  --arg prrepo "$DRAFT_REPO" \
  --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{id:$id, repoPath:$repo, worktreePath:$wt, branch:$branch, baseRef:$base, title:$title, body:$body,
    sessionId:(if $session == "" then null else $session end),
    draftPRNumber:(if $pr == "" then null else ($pr | tonumber) end),
    draftPRRepo:(if $prrepo == "" then null else $prrepo end), createdAt:$now}')
# Re-registering keeps createdAt and reviewedHead from the existing record.
if [ -f "$FILE" ]; then jq --argjson new "$NEW" '. + ($new | del(.createdAt))' "$FILE"; else echo "$NEW"; fi > "$FILE.tmp"
mv "$FILE.tmp" "$FILE"
```

4. Tell the user in one line that the branch is ready for review in PRDesk.

## Receiving a review

A message starting with "Review from PRDesk" is the user's own review, sent from their PRDesk app straight into this session (it shows up as a message from another session) or pasted by them. It lists line comments as `path:line`, the quoted diff lines, then the comment.

- Address every comment with **new commits** on the same branch. Never amend, rebase, squash or force-push.
- For a local trial, don't push. If the change warrants it, update `title`/`body` in `~/.prdesk/trials/<id>.json` (edit those fields only).
- For a GitHub PR, push the new commits with a plain `git push` and update the title/body with `gh pr edit` if warranted.
- Reply briefly with what changed per comment, or why you disagree.
