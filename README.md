# LGTM

LGTM is a macOS app for reviewing the work Claude Code does for you. Instead of opening draft PRs, sessions register
their branches as local trials; you read the diff, comment on lines and send the review back to the session that
wrote it, which answers each comment. Your open GitHub PRs and notifications sit beside them, grouped into projects
that share notes across sessions.

## Features

- **Reviews**: a GitHub-style diff of a trial or PR with line comments, threaded replies from Claude, and a
  Conversation view of the PR's timeline, checks and reviewers.
- **Priority**: mark a trial critical, high, medium or low from its context menu, or let Claude do it with `lgtm`, and
  filter the sidebar by it from the filter popover, or sort by it there or in View › Sort By.
- **Publish**: Claude first removes what only you understand from the title and description: names of unpublished trials
  (published ones become PR references), projects, LGTM itself. If the commit messages have some too, LGTM squashes the
  branch into one commit with a clean message, unless it was already pushed or another branch is built on it. The old
  commits stay under `refs/lgtm/squashed/`. If Claude fails, nothing goes out until you try again or pick Publish As Is.
  A session you ask to publish does the same with `lgtm trial publish`, while LGTM is running; it stops if you have
  review comments you haven't sent.
- **Private notes**: what Claude wants you alone to know about a trial (`lgtm trial register --notes-file`), shown above its
  description. Its PR keeps them in LGTM after publishing.
- **Inbox**: GitHub notifications, opened in place and marked done from the app.
- **Projects**: trials, PRs and sessions grouped by the work they belong to, with a shared `NOTES.md`.
  **New Thread…** (⌘N, the project's page, or a right-click on it; a long-press on its header on the iPhone) starts Claude
  on the project itself, with its notes, its open PRs and trials, and what you ask, in the repo you pick.
  A project with no trial or open PR left and no thread running gets a green checkmark, and shows under **Needs Me** and **Now** too.
- **Groups**: trials and PRs with one goal that ship together, as one sidebar row showing how far along they are ("1 of 3
  published", "Ready to merge"). A group sits inside one project or outside all of them; moving some of its reviews to
  another project takes them out, moving all of them moves it. Right-click reviews on the Mac, or long-press one on the
  iPhone, to group them. **Smart Publish** on a group publishes what isn't out yet and has Claude link all its PRs. **Smart Deploy** shows up
  once two of its PRs are approved, green and free of conflicts: Claude deploys the ready ones in the order they need and
  follows each rollout. On the Mac both also work on reviews selected in the sidebar without a group. The
  Mac also gives a group a page and moves it between projects; the iPhone edits it from its row, as it does everything.
- **Quick actions**: "Address review comments" and "Fix CI" start a background Claude session in a worktree.
- **Cleanup**: File → Show Cleanup scans known repositories for LGTM worktrees, sorted by disk usage. Inspect them
  in Finder or confirm removal of a clean checkout. When a listed PR disappears, LGTM confirms closure or merge
  with GitHub and automatically removes eligible LGTM worktrees at the final PR commit, keeping local branches.
  Merges through LGTM follow the merge sheet’s separate worktree and branch removal choice.
- **Merge**: merge or enable auto-merge with the repo's settings, then remove the worktrees LGTM made for the PR.
- **Stacks**: a stacked PR shows its place in the stack ("2/3") in the sidebar and its header, whose menu opens the
  stack's other PRs. Merging one merges the open PRs below it too, all or none, through GitHub's stack merge,
  so an approved PR isn't ready to merge or deploy until those below it are: it reads "Blocked by #12". On the
  Mac, View merge status opens the merge sheet, which says why; the iPhone, which has no sheet, leaves it out. Trials
  stack too: one whose base (`lgtm trial register --base`) is the branch of another trial or of your PR is on top of it,
  and the pill and menu show trials and PRs together. Publishing one adds its PR to the GitHub stack, or starts it. GitHub
  only adds to a stack's top, so publish from the bottom; several selected trials go out in that order by themselves.
- **iPhone**: Settings › iPhone pairs an iPhone by QR code. The Mac publishes the sidebar and its reviews, sealed with
  the pairing key, to a relay (`Relay/`); the phone shows them in the same page and queues actions (comments, replies,
  approve, merge, reviewers, snoozing reviews and projects, discarding trials, quick actions) that the Mac runs when it is awake, refusing a merge if the branch moved.
  Notifications go through ntfy. See `docs/plans/mobile-app.md`.
- **Snooze** for a review or a whole project (right-click it, or hold its header on the iPhone): a snoozed project folds
  below the others with everything in it, reviews that join it later too, and counts nowhere until it wakes. Also a "handled" mark for changes-requested PRs, a "my turn" mark for PRs awaiting review that actually wait on you, set by itself when
  someone comments until you reply, push or unmark it (Claude reads the comment, and unmarks one that asks nothing of you), a menu bar list and a Dock badge for what needs you; Settings › Badge picks what they count.

## How it talks to Claude Code

- The **`local-pr` skill** (`claude/local-pr`) tells sessions to register a trial instead of opening a draft PR, and
  how to answer a review.
- The **`lgtm` CLI** is what sessions run: `lgtm trial register`, `lgtm trial publish`, `lgtm project join`,
  `lgtm group create`, `lgtm group add`, `lgtm reply`. It prints JSON; `lgtm --help` lists the commands.
- **Live sessions**: a review goes straight into the running session that owns the branch, over Claude Code's session
  messaging socket.
- **Background sessions**: with no live session, LGTM resumes the branch's session, or starts one, with `claude --bg`.
  Quick actions run the same way. If none of that works, the review is copied to the clipboard.
- **T3 Code**: with Settings › Agent Work set to T3 Code, new quick actions and review sessions start as T3 threads in
  LGTM's worktree. A session T3 runs gets reviews through `t3 thread send` and opens in T3, whatever the setting.
  Threads start in auto mode once you connect LGTM to T3 there and approve it with Auto access; otherwise supervised.
- **Thread panel**: with Agent Work set to T3 Code, a column of its own beside the review (⌃⌘T) shows the T3 thread a
  review goes to, live, in T3's own page. That is the thread the last review went to, else the one that registered the
  trial, which its PR keeps once published, else one T3 linked to the PR. A quick action's banner shows that action's
  thread there instead. Sign In to T3 there once; it only gets to read and message threads. The panel is Mac only: on
  the phone, the T3 button in a review's bottom bar opens the thread in the T3 Code app, which has to be connected to
  this Mac.
  With Agent Work set to Claude there is no panel, and sessions open in their own app.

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

## iPhone app and relay

```sh
LGTM_TEAM_ID=<team id> scripts/build-ios.sh   # builds iOS/ with free provisioning and installs it with devicectl
scripts/build-ios.sh --simulator              # only checks it builds
(cd Relay && swift run lgtm-relay)            # the relay; LGTM_RELAY_PORT, LGTM_RELAY_DB and others configure it
```

Free provisioning lasts 7 days. While a phone is paired, LGTM on the Mac checks every 6 hours and, once the phone's
profile is 3 days old, runs `scripts/renew-ios.sh`, which installs a new profile without touching the app. The phone has
to be reachable from the Mac at least once in the 4 days left. The certificate lasts a year; after it changes, run
`build-ios.sh`. Both scripts need `brew install xcodegen`.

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
