---
name: local-pr
description: Use whenever you are about to open a draft pull request (`gh pr create --draft`, or a PR for a trial change, fix or experiment the user hasn't asked to publish). Instead of opening it, finish the work as a local branch registered for review in LGTM. Also use when the user asks you to publish a trial, or when you receive a message whose text starts with "Review from LGTM", including one LGTM relays as a message from another session.
---

# Local PR for LGTM

The user reviews trial changes locally in the LGTM app instead of as GitHub drafts. Where you would open a draft PR, register the branch instead. Don't push and don't run `gh pr create`. Everything goes through the `lgtm` CLI (`lgtm <command> --help` for details); it prints JSON and never needs files edited by hand.

## Finishing a trial

1. Commit everything on your branch; the working tree must be clean. Never leave work on `main`.
2. Write the title and body **exactly as you would for the PR**, following the user's PR rules (title, body, size, voice). Reviewers see only GitHub, so the title, body, commit messages and code comments never mention trials, LGTM, this session, the project or audit the work belongs to, or a branch that isn't on GitHub. What only the user needs, such as how it merges with other trials, goes in `--notes-file`: LGTM shows it above the description and never publishes it.
3. Suggest 1–3 reviewers who maintain the code you touched, never the user or a bot: check `.github/CODEOWNERS`, then who committed to those files in the last year, mapped to GitHub logins:

```bash
SLUG=$(gh repo view --json nameWithOwner -q .nameWithOwner); ME=$(gh api user -q .login)
git diff --name-only origin/main...HEAD | head -10 | while read -r f; do   # the PR's base
  gh api "repos/$SLUG/commits?path=$f&since=$(date -v-1y +%FT%TZ)&per_page=30" -q '.[].author.login // empty'
done | grep -vx -e "$ME" -e '.*\[bot\]' | sort | uniq -c | sort -rn | head
```

   Give each a one-line reason naming what they own ("Wrote most of RealTime/DataSources this year"). Suggest nobody if nobody stands out.
4. Register the branch from its worktree. Add `--base <ref>` when the PR wouldn't target origin's default branch, as for a stack (see **Stacks**), `--draft-pr <n>` when the branch already has a GitHub draft, `--follows owner/name#n` when it follows up another PR, and `--priority <level>` for how much it matters, which the user can sort by:

   - `critical`: in production now, someone outside the company can abuse it with little or no access (read or change other people's data, move money, get credentials, run code, take a service down), or data is being lost or wrong for users right now. Keep this list short, about 5 to 10% of trials.
   - `high`: serious, but needs some access, luck or a second flaw; or a bug users hit now, a crash outside input can cause, or a trial that other trials wait for
   - `medium`: a normal fix or improvement, hardening behind another protection, an internal tool, a routine update
   - `low`: cleanup, docs, studies and experiments, or extra protection with no realistic attack

   When unsure between two levels, pick the lower one. Two trials that only work together both get the higher level of the two.

```bash
lgtm trial register --title '…' --priority medium --suggest 'login: reason' --body-file - <<'MD'
…
MD
```

   When the priority changes, or the user names one, set it with `lgtm trial update <id> --priority high` (`none` clears it). When registering a trial again, leave `--priority` out: the user may have changed it.

   It joins this session's project (or the followed PR's) by itself; `projectId` in its output says which.

   If it must wait for another trial or PR to merge first, snooze it and say why in the notes; it wakes when that one merges or closes (a trial once it's published from LGTM):

```bash
lgtm trial snooze <id> --until-trial <other trial id> --note 'pins its shared workflow'   # or --until-pr owner/name#12
```
5. If `projectId` is null, check for this session's other trials in no project: `lgtm trial list --session "$CLAUDE_CODE_SESSION_ID" --loose`. If there are others, or this session already opened other PRs, follow **Starting a project**.
6. Tell the user in one line that the branch is ready for review in LGTM (and in which project, if any), as a markdown link to the `url` from `trial register`'s output, which opens the trial in LGTM. Copy it as printed: it depends on whether a phone is paired. A project's `url` from `lgtm project create` or `join` opens its page the same way.
7. Remove the branch's worktree once no agent, review pass or build still needs it, as **Removing the worktree** says. Don't wait for the user's review.

A trial that's abandoned or superseded comes out of LGTM with `lgtm trial delete <id>`; it doesn't touch git, so delete the branch and worktree yourself if they should go too.

## Publishing

The user publishes from LGTM, or asks you to. Only when they ask for that trial, or that stack, run:

```bash
lgtm trial publish <id>
```

Never push the branch or run `gh pr create` or `gh pr ready` instead: LGTM removes internal references, asks the reviewers, links the stack and hands the review over to the PR. It can take several minutes, so give the command a 10-minute timeout; if it's cut short, run it again to get the result. Publish a stack from the bottom, one at a time.

Give the user the PR as a markdown link to the `url` it prints, and pass on any `warning`. When it fails, tell them why. Add `--as-is`, which skips the cleanup, only if they agree to it. From then on it's a GitHub PR: later commits go out with a plain `git push`.

## Stacks

When work splits into parts that each need the one before, make it a stack: one branch per part, each started from the branch below, as with `gh stack`. Register them bottom up, each one above the first with the branch below as its base:

```bash
lgtm trial register --base gcamp/parser-errors --title '…' …   # the branch below: a trial's, or a published PR's
```

LGTM shows them as one stack ("2/3"). When the user publishes one, its PR joins the stack on GitHub, so never run `gh stack submit`, `link` or `push` for trials. Independent parts aren't a stack: each goes on the default branch.

After new commits on one, bring the branches above it up to date, from the bottom. To put a trial on another base, move its branch, then run `lgtm trial update <id> --base <ref>`.

## Removing the worktree

The branch is what LGTM needs, not the folder: without it, LGTM shows the diff and publishes from the main clone. So a worktree goes as soon as its work is registered, or pushed for a GitHub PR:

1. Run `git status --ignored` in it. Dependencies, build output and caches can go. Move bench data, logs or anything else that can't be regenerated out of it, or ask the user.
2. From the main clone, run `git worktree remove <path>` and keep the branch. Use `--force` only when git refuses because of submodules, after checking that the tree is clean and every submodule commit is pushed.

Leave a worktree that another session made or is using, or that another unfinished branch still needs. Leave the one this session runs in too, and tell the user it can go.

To work on the branch again, run `git worktree add <path> <branch>` from the main clone.

## Starting a project

A project groups one body of work's trials and PRs in LGTM, with a shared `NOTES.md`. Once this session has made more than one trial or PR and they're in no project, **ask the user** whether to start one, proposing a short name for the session's overall work (e.g. "widgetLib bug hunt"). Never create one for a single trial unless the user asks. Only if they say yes:

```bash
ID=$(lgtm project create --name '…' | jq -r .id)
lgtm project join "$ID" --trial <trial id>… --pr owner/name#12 …   # this session's loose trials and PRs; adds the session too
```

Joined the wrong thing? `lgtm project leave "$ID" --session <id>… --trial <id>… --pr owner/name#12 …` takes it back out.

Then write the notes (below).

## Project notes

Whenever you work in a project (you joined one above, or a "Review from LGTM" message or a prompt from LGTM names one), read its notes first: `lgtm project notes <id>` prints the path of its `NOTES.md`. Before you finish, edit that file with what a future session needs: decisions and why, measurements, gotchas, open questions, and one line per PR or trial on what it does. It is not a log of the conversation: keep it tidy by rewriting sections rather than appending forever.

## Receiving a review

A message starting with "Review from LGTM" is the user's own review, sent from their LGTM app straight into this session (it shows up as a message from another session), pasted by them, or the first message of a background session LGTM started for the branch. Each line comment is `[c1] path:line`, the quoted diff lines, then the comment; a follow-up quotes the earlier comment it replies to.

- If the branch's worktree is gone, add it back first, and remove it again when you're done (**Removing the worktree**).
- Address every comment with **new commits** on the same branch. Never amend, rebase, squash or force-push.
- For a local trial, don't push. If the change warrants it, update its title, body or notes with `lgtm trial update <id> --title '…' --body-file -` (`--notes-file` for the notes); `--draft-pr <n>` links it to a GitHub draft the branch gained since.
- For a GitHub PR, push the new commits with a plain `git push` and update the title/body with `gh pr edit` if warranted.
- If the message names an LGTM project, read and update its notes as **Project notes** says.
- Then answer **every** comment with the `lgtm reply` command the message names, one call per comment id. Answer questions directly even when no code changes; when you changed code, say what and list the commits. LGTM shows each answer under its comment:

```bash
lgtm reply <review key> --comment c1 --commit "$(git rev-parse HEAD)" --body-file - <<'MD'
It rejects `null` before the compare, so a missing field no longer passes the lint.
MD
```

  Use `--overall` instead of `--comment` for an answer to the review as a whole.
- Keep your chat reply to one line; the answers live in LGTM.
