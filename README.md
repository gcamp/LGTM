# LGTM

LGTM is a macOS app for reviewing the work Claude Code does for you. Instead of opening draft PRs, sessions register
their branches as local trials; you read the diff, comment on lines and send the review back to the session that
wrote it, which answers each comment. Your open GitHub PRs and notifications sit beside them, grouped into projects
that share notes across sessions.

## Features

- **Reviews**: a GitHub-style diff of a trial or PR with line comments, threaded replies from Claude, and a
  Conversation view of the PR's timeline, checks and reviewers.
- **Inbox**: GitHub notifications, opened in place and marked done from the app.
- **Projects**: trials, PRs and sessions grouped by the work they belong to, with a shared `NOTES.md`.
- **Quick actions**: "Address review comments" and "Fix CI" start a background Claude session in a worktree.
- **Cleanup**: File → Show Cleanup scans known repositories for LGTM worktrees, sorted by disk usage. Inspect them
  in Finder or confirm removal of a clean checkout. When a listed PR disappears, LGTM confirms closure or merge
  with GitHub and automatically removes eligible LGTM worktrees at the final PR commit, keeping local branches.
  Merges through LGTM follow the merge sheet’s separate worktree and branch removal choice.
- **Merge**: merge or enable auto-merge with the repo's settings, then remove the worktrees LGTM made for the PR.
- **Stacks**: a stacked PR shows its place in the stack ("2/3") in the sidebar and its header, whose menu opens the
  stack's other PRs. Merging one merges the open PRs below it too, all or none, through GitHub's stack merge.
- **Snooze**, a "handled" mark for changes-requested PRs, a "my turn" mark for PRs awaiting review that actually wait on you, a menu bar list and a Dock badge for what needs you.

## How it talks to Claude Code

- The **`local-pr` skill** (`claude/local-pr`) tells sessions to register a trial instead of opening a draft PR, and
  how to answer a review.
- The **`lgtm` CLI** is what sessions run: `lgtm trial register`, `lgtm project join`, `lgtm reply`. It prints JSON;
  `lgtm --help` lists the commands.
- **Live sessions**: a review goes straight into the running session that owns the branch, over Claude Code's session
  messaging socket.
- **Background sessions**: with no live session, LGTM resumes the branch's session, or starts one, with `claude --bg`.
  Quick actions run the same way. If none of that works, the review is copied to the clipboard.
- **T3 Code**: with Settings › Agent Work set to T3 Code, new quick actions and review sessions start as T3 threads in
  LGTM's worktree. A session T3 runs gets reviews through `t3 thread send` and opens in T3, whatever the setting.
  Threads start in auto mode once you connect LGTM to T3 there and approve it with Auto access; otherwise supervised.

## State

Everything lives in `~/Library/Application Support/LGTM`: `LGTM.sqlite` holds trials, projects, review comments,
replies and the rest, and `Projects/<id>/NOTES.md` holds each project's notes. The app and the CLI share the
database and notice each other's changes.

## Build and install

```sh
scripts/build-app.sh      # builds ~/Applications/LGTM.app and installs the CLI at ~/.local/bin/lgtm
scripts/install-skill.sh  # links ~/.claude/skills/local-pr to claude/local-pr
```

The app is signed with your Apple Development certificate (or `$LGTM_SIGN_IDENTITY`) so macOS keeps its notification
and badge permissions across rebuilds; without one it falls back to ad-hoc signing, which resets them.

## Tests and debug runs

```sh
swift test
```

`LGTM_DEBUG=<command>` runs a debug command instead of launching, prints what it finds and exits; snapshots render
offscreen to `/tmp/lgtm-snapshot-*.png`. Point `LGTM_HOME` at a copy of the state first: some commands write.

```sh
LGTM_HOME=/tmp/lgtm-home LGTM_DEBUG='snapshot:pr:owner/repo#123' .build/debug/LGTMApp
```

The commands are listed in `Sources/LGTMApp/Debug/DebugCommands.swift`, and every `LGTM_DEBUG_*` variable that tunes
them (window width, filters, what a snapshot sends) in `Sources/LGTMApp/Debug/DebugEnvironment.swift`.
