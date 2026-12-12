---
name: local-pr
description: Use whenever you are about to open a draft pull request (`gh pr create --draft`, or a PR for a trial change, fix or experiment the user hasn't asked to publish). Instead of opening it, finish the work as a local branch registered for review in PRDesk. Also use when you receive a message whose text starts with "Review from PRDesk", including one PRDesk relays as a message from another session.
---

# Local PR for PRDesk

The user reviews trial changes locally in PRDesk instead of as GitHub drafts. Where you would open a draft PR, register the branch instead. Don't push and don't run `gh pr create`.

## Finishing a trial

1. Commit everything on your branch; the working tree must be clean. Never leave work on `main`.
2. Write the title and body **exactly as you would for the PR**, following the user's PR rules (title, body, size, voice).
3. Suggest 1–3 reviewers who maintain the code you touched, never the user or a bot: check `.github/CODEOWNERS`, then who committed to those files in the last year (`git shortlog -sn --since=1.year -- <files>` for names), mapped to GitHub logins:

```bash
SLUG=$(gh repo view --json nameWithOwner -q .nameWithOwner); ME=$(gh api user -q .login)
git diff --name-only origin/main...HEAD | head -10 | while read -r f; do   # the PR's base
  gh api "repos/$SLUG/commits?path=$f&since=$(date -v-1y +%FT%TZ)&per_page=30" -q '.[].author.login // empty'
done | grep -vx -e "$ME" -e '.*\[bot\]' | sort | uniq -c | sort -rn | head
```

   Give each a one-line reason naming what they own ("Wrote most of RealTime/DataSources this year"). Leave `SUGGESTED` as `[]` if nobody stands out.
4. Write the record with this script, filling in `TITLE`, `BODY` and `SUGGESTED`:

```bash
set -euo pipefail
WORKTREE=$(git rev-parse --show-toplevel)
REPO=$(cd "$(git rev-parse --path-format=absolute --git-common-dir)/.." && pwd)
BRANCH=$(git rev-parse --abbrev-ref HEAD)
BASE=origin/main   # the branch the PR would target
DRAFT_PR=          # number of the GitHub draft this branch already has, if any
FOLLOWS=           # "owner/name#n" of the PR this branch follows up, if any
DRAFT_REPO=$([ -n "$DRAFT_PR" ] && gh repo view --json nameWithOwner -q .nameWithOwner || true)
ID="$(basename "$REPO")-$(printf %s "$BRANCH" | tr -c 'A-Za-z0-9._-' '-')"
TITLE='…'
BODY=$(cat <<'MD'
…
MD
)
SUGGESTED='[]'     # step 3's picks: [{"login":"…","reason":"…"}]
FILE=~/.lgtm/trials/$ID.json
mkdir -p ~/.lgtm/trials ~/.lgtm/projects
NEW=$(jq -n --arg id "$ID" --arg repo "$REPO" --arg wt "$WORKTREE" --arg branch "$BRANCH" --arg base "$BASE" \
  --arg title "$TITLE" --arg body "$BODY" --arg session "${CLAUDE_CODE_SESSION_ID:-}" --arg pr "$DRAFT_PR" \
  --arg prrepo "$DRAFT_REPO" --argjson suggested "$SUGGESTED" \
  --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{id:$id, repoPath:$repo, worktreePath:$wt, branch:$branch, baseRef:$base, title:$title, body:$body,
    sessionId:(if $session == "" then null else $session end),
    draftPRNumber:(if $pr == "" then null else ($pr | tonumber) end),
    draftPRRepo:(if $prrepo == "" then null else $prrepo end), suggestedReviewers:$suggested, createdAt:$now}')
# Re-registering keeps createdAt, reviewedHead and the reviewers the user picked from the existing record.
if [ -f "$FILE" ]; then jq --argjson new "$NEW" '. + ($new | del(.createdAt))' "$FILE"; else echo "$NEW"; fi > "$FILE.tmp"
mv "$FILE.tmp" "$FILE"

# join_project <id> [trial id…]: creates the project if new (named $NAME), adds this session, the trials and
# the space-separated "owner/name#n" keys in $PRS, and tags the trials. Atomic and safe to rerun.
join_project() {
  local id=$1 dir=~/.lgtm/projects/$1; shift
  mkdir -p "$dir"
  [ -f "$dir/NOTES.md" ] || printf '# %s\n' "${NAME:-$id}" > "$dir/NOTES.md"
  [ -f "$dir/project.json" ] || echo '{}' > "$dir/project.json"
  jq --arg id "$id" --arg name "${NAME:-$id}" --arg s "${CLAUDE_CODE_SESSION_ID:-}" --arg prs "${PRS:-}" \
    --arg now "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --args \
    '.id = $id | .name //= $name | .createdAt //= $now | .archived //= false
     | .sessionIds = ((.sessionIds // []) + ([$s] - [""]) | unique)
     | .trialIds = ((.trialIds // []) + $ARGS.positional | unique)
     | .pullRequests = ((.pullRequests // []) + ($prs | ascii_downcase | split(" ") - [""]) | unique)' \
    "$@" < "$dir/project.json" > "$dir/project.json.tmp" && mv "$dir/project.json.tmp" "$dir/project.json"
  local t f
  for t in "$@"; do
    f=~/.lgtm/trials/$t.json
    jq --arg p "$id" '.projectId = $p' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
  done
}

# Join this session's project, else the project of the PR this branch follows up.
PROJECT=$(find ~/.lgtm/projects -maxdepth 2 -name project.json -exec cat {} + 2>/dev/null \
  | jq -rs --arg s "${CLAUDE_CODE_SESSION_ID:-}" --arg pr "$(printf %s "$FOLLOWS" | tr A-Z a-z)" \
    '(map(select($s != "" and ((.sessionIds // []) | index($s)))) + map(select($pr != "" and ((.pullRequests // []) | index($pr)))))[0].id // empty')
if [ -n "$PROJECT" ]; then
  join_project "$PROJECT" "$ID" && echo "project: $PROJECT"
else  # this session's other trials that are in no project
  find ~/.lgtm/trials -name '*.json' -exec cat {} + | jq -r --arg s "${CLAUDE_CODE_SESSION_ID:-}" --arg id "$ID" \
    'select($s != "" and .sessionId == $s and .id != $id and .projectId == null) | "other trial: \(.id)\t\(.title)"'
fi
```

5. If it printed `other trial:` lines, or this session already opened other PRs, follow **Starting a project**.
6. Tell the user in one line that the branch is ready for review in PRDesk (and in which project, if any).

## Starting a project

A project groups one body of work's trials and PRs in PRDesk, with a shared `NOTES.md`. Once this session has made more than one trial or PR and they're in no project, **ask the user** whether to start one, proposing a short name for the session's overall work (e.g. "widgetLib bug hunt"). Never create one for a single trial unless the user asks. Only if they say yes, run this with the `join_project` definition from the script above:

```bash
NAME='…'                                                  # the name they agreed to
PRS='owner/name#12 owner/name#13'                         # PRs this session opened, if any
PROJECT=$(printf %s "$NAME" | tr A-Z a-z | tr -cs 'a-z0-9' '-' | sed 's/^-//; s/-$//')
[ -d ~/.lgtm/projects/$PROJECT ] && PROJECT="$PROJECT-$(date +%s)"
join_project "$PROJECT" $(find ~/.lgtm/trials -name '*.json' -exec cat {} + \
  | jq -r --arg s "$CLAUDE_CODE_SESSION_ID" 'select(.sessionId == $s and .projectId == null) | .id')
```

Then write the notes (below).

## Project notes

Whenever you work in a project (you joined one above, or a "Review from PRDesk" message or a prompt from PRDesk names one), read its `~/.lgtm/projects/<id>/NOTES.md` first. Before you finish, update it with what a future session needs: decisions and why, measurements, gotchas, open questions, and one line per PR or trial on what it does. It is not a log of the conversation: keep it tidy by rewriting sections rather than appending forever.

## Receiving a review

A message starting with "Review from PRDesk" is the user's own review, sent from their PRDesk app straight into this session (it shows up as a message from another session), pasted by them, or the first message of a background session PRDesk started for the branch. Each line comment is `[c1] path:line`, the quoted diff lines, then the comment; a follow-up quotes the earlier comment it replies to.

- Address every comment with **new commits** on the same branch. Never amend, rebase, squash or force-push.
- For a local trial, don't push. If the change warrants it, update `title`/`body` in `~/.lgtm/trials/<id>.json` (edit those fields only).
- For a GitHub PR, push the new commits with a plain `git push` and update the title/body with `gh pr edit` if warranted.
- If the message names a PRDesk project, read and update its notes as **Project notes** says.
- Then answer **every** comment in the replies file the message names, one line per comment id. Answer questions directly even when no code changes; when you changed code, say what and list the commits. PRDesk shows each answer under its comment:

```bash
REPLIES=~/.lgtm/replies/KEY.jsonl   # the exact path from the review message
mkdir -p ~/.lgtm/replies
reply() {  # reply <comment id, or "" for an overall reply> <markdown body> [commit sha…]
  jq -nc --arg c "$1" --arg body "$2" --args '{comment:(if $c == "" then null else $c end), body:$body,
    commits:$ARGS.positional, at:(now | todate)}' "${@:3}" >> "$REPLIES"
}
reply c1 "It rejects \`null\` before the compare, so a missing field no longer passes the lint." "$(git rev-parse HEAD)"
```

- Keep your chat reply to one line; the answers live in the replies file.
