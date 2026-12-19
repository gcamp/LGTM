# iPhone app

Review and act on LGTM from the phone, including on the commute when the laptop is asleep in a bag. Actions taken
there queue up and run when the Mac wakes.

## Decisions

- **Native app on a free Apple ID.** No $99 developer account until the app proves itself. A free account can't use
  CloudKit or APNs, so sync goes through our own relay and notifications through ntfy.
- **Personal project, not a work one.** LGTM stays out of work repos and Apple team.
- **The Mac is the only actor.** It owns trials, worktrees and Claude sessions, and it is the only thing that talks
  to GitHub (`gh`). The phone and the relay hold no GitHub token.
- **A relay on Unraid, not a direct connection to the laptop.** The laptop is often asleep; the relay keeps the last
  snapshot readable and queues actions until the Mac wakes.
- **Tailscale, not a Cloudflare hostname.** The relay is reachable only on the tailnet, with an ACL limiting it to
  the Mac and the phone. The phone keeps Tailscale on demand.
- **ntfy, not Home Assistant**, for notifications.

## Pieces

| Piece | Role |
|---|---|
| Relay (`unraid/lgtm-relay` in gcamp-infra, a compose stack) | Dumb store: SQLite of opaque documents and an action queue. Knows nothing of LGTM's model, so LGTM changes rarely touch it. Swift + Hummingbird. |
| LGTM on the Mac | Publishes what changed; holds a live connection to the relay while awake so phone actions land in seconds; drains the queue on wake. |
| iPhone app | Reads the snapshot, queues actions, shows each as queued → done or failed. Diffs and conversations reuse `Sources/LGTMApp/Web` in a `WKWebView`. |
| ntfy (Unraid) | Notifications, with `upstream-base-url: https://ntfy.sh` for instant iOS delivery; ntfy.sh sees only a message id. Tapping opens `lgtm://review/…`. |

## Data

**Mac → relay**

- An index of what needs you (the sidebar's trials, PRs and inbox).
- One document per review: diff, threads, checks, versioned by head SHA and addressed by content hash, so only
  changed documents upload.

**Phone → relay → Mac: actions**

- Comment on a line, send a review to its session, reply in the conversation, approve, merge or enable auto-merge,
  snooze, mark done or handled, and the quick actions (Address review comments, Fix CI, Rebase and Fix Conflicts).
- Each action has a UUID (the Mac remembers executed ids, so retries and replays never run twice) and the head SHA it
  was taken against:
  - merge passes it as GitHub's expected `sha` and refuses if the branch moved;
  - approve pins `commit_id` to it;
  - line comments on a moved branch land as outdated, as GitHub does.

**Mac → relay: results** per action, plus a "your queued actions ran" notification on wake.

## Security

Every document and action is sealed with AES-GCM (CryptoKit) under a key shared once between Mac and phone by QR
code. The relay stores only ciphertext.

| Whoever controls the relay can… | |
|---|---|
| read code or threads | no |
| forge an action (e.g. a merge) | no: AES-GCM authenticates, the Mac rejects anything not sealed with the key |
| replay an old action | no: executed ids are remembered |
| drop or delay actions | yes: the phone shows them stuck at queued |
| see metadata (sizes, timing, counts) | yes |

The shared key, on the Mac and in the phone's keychain, is the real secret. Notification text stays generic
("Claude replied on repo#123"), never code.

## Deployment

- Free provisioning expires after **7 days**. `scripts/build-ios.sh` builds and reinstalls over the network with
  `xcrun devicectl device install app`, run as part of the ship flow, so every ship resets the clock. After a quiet
  week, rerun it.
- Free limits: 3 apps per device, 10 new app ids per week.
- SwiftPM can't build an iOS app alone: add a small Xcode project depending on `LGTMCore`. `.gitignore` ignores
  `*.xcodeproj`, so generate it (XcodeGen `project.yml`) or unignore that one project.

## Phases

1. **Relay and publisher, read-only.** Relay stack on Unraid, tailnet only. LGTM publishes the encrypted index and
   review documents. QR pairing.
2. **iPhone app, read-only.** List and review screens over the web views, deep links, `build-ios.sh` in the ship flow.
3. **Actions.** The queue, the Mac executor with SHA checks, result states on the phone.
4. **Notifications.** ntfy server, Mac publishes on Claude replies, CI failures and queue drains.

After living with it a couple of weeks: decide on the $99 account, which would allow APNs sent by the Mac directly.

## Out of scope

- Cleanup, worktrees, editing project notes, anything touching files.
- GitHub events while the Mac sleeps (new review requests, CI on others' PRs): that needs an always-on poller with a
  token, which would make the relay smart. GitHub's iOS app covers it.

## Open questions

- Which reviews to publish: everything in the sidebar, or cap by recency and size?
- How long the relay keeps results and superseded documents.
- Key rotation and re-pairing a new phone.
