import Foundation

/// `LGTM_DEBUG=<command>` runs one of these instead of launching normally, prints what it finds and exits. Snapshots
/// render offscreen to /tmp/lgtm-snapshot-*.png; nothing writes to GitHub except `live-actions`. <target> is trial:<id> or pr:<owner/name>#<n>.
///
/// - `review:<target>`: the diffs and the formatted review
/// - `cleanup:<target>`: what publishing would make Claude change in its text and commits, changing nothing
/// - `snapshot:<target>`: the main window on it (a PR's Conversation, then Changes; a comment typed on a trial)
/// - `snapshot:inspector:<target>`: the review's inspectors alone, Conversation and Changes
/// - `snapshot:project[:<id>]`: a project page, its notes whole, its waiting tails, New Thread and the filter popover
/// - `snapshot:inbox`: the inbox, its rows with and without hover, a PR's conversation and changes, an issue and a
///   summary; then a PR's and an issue's actions (composer, reply, resolve, reactions, close menu), dry run.
///   `snapshot:inbox-actions` renders only those
/// - `projects`, `prs`, `inbox`, `storage`, `recent-merges`: the grouping, the PRs, the inbox and the database, read-only
/// - `feedback`: the PRs with unanswered feedback, and whether Claude says it needs the user, changing nothing
/// - `merge:<pr>`, `snapshot:merge:<pr>`: the merge settings and blockers, the sheet before and after a dry-run merge
/// - `reviewers:<target>`, `snapshot:reviewers:<target>`: the reviewer suggestions, and the Add Reviewer picker
/// - `quick-action:<action>:<target>`: a quick action's plan and prompt; `quick-action-e2e:<repo>:<branch>` really runs one
/// - `snapshot:settings`: each pane of the Settings window, and the Agents pane with T3 Code picked
/// - `dock-menu`: the Dock icon's menu
/// - `t3-connect`, `t3-connection`, `t3-disconnect`: LGTM's connection to T3 Code for auto mode
/// - `snapshot:thread:<target>[,<target>]`: the thread panel on each review, signing in to T3 if needed
/// - `claude-health`: the Claude Code and T3 Code checks and the Claude Code Settings section
/// - `live-actions`: with LGTM_DEBUG_LIVE=<owner/name>, really runs every conversation action on a throwaway PR and
///   issue in that repo, the only one it writes to, then closes them and deletes its branches
/// - `inbox-shelf`: GitHub's notification bar forms on a thread page, and Done pressed with GitHub blocked
/// - `phone-inbox`: the inbox threads the phone reads from the relay and the document each opens; run it from a copy
///   signed like the installed app, or the pairing key's Keychain prompt blocks it
/// - `phone-pairing`: the current pairing's link, for a simulator's `LGTM_PAIRING`; signed like `phone-inbox`
/// - `send:<cwd>:<text>`: delivers <text> live to the only Claude session in <cwd>
/// - `deliver:<session id>:<cwd>:<text>`: delivers <text> as a review to that session goes (T3 thread, live, resumed or
///   new), then follows the run until it settles
/// - `launch`: when each source arrives at launch and how the sidebar's rows fill, in ms since the process started
/// - `bench:selection`: how long the main window takes to show a new sidebar selection (main-thread CPU and wall time)
/// - `bench:sidebar`: what a trial edit, a refresh, a filter change and a resize cost the main thread, and a
///   fingerprint of the rows
/// - `bench:inbox-done`: whether ⇧⌘D pressed quickly down the inbox ever beeps, and how long each Done takes; LGTM_HOME
///   on a copy whose `inbox_done` rows were deleted lists enough threads
/// - `sidebar-table`: clicks, keys and menus on the sidebar's table, each checked
/// - `sidebar-ghosts`: random walks through merges, snoozes, filters and clicks, looking for rows the sidebar draws out of
///   place, twice or not at all; LGTM_HOME on an empty folder, LGTM_DEBUG_SEED and LGTM_DEBUG_ROUNDS pick the walks
@MainActor
enum DebugCommands {
    static func run(_ command: String, app: DebugApp) {
        Task {
            if await !dispatch(command, app: app) { print("Unknown LGTM_DEBUG command: \(command)") }
            exit(0)
        }
    }

    private static func dispatch(_ command: String, app: DebugApp) async -> Bool {
        if await InspectorDebug.run(command, app: app) { return true }
        if await ReviewDebug.run(command, app: app) { return true }
        if await ProjectDebug.run(command, app: app) { return true }
        if await InboxDebug.run(command, app: app) { return true }
        if await MergeDebug.run(command, app: app) { return true }
        if await ReviewerDebug.run(command, app: app) { return true }
        if await QuickActionDebug.run(command, app: app) { return true }
        if await LiveActionsDebug.run(command, app: app) { return true }
        if await LaunchDebug.run(command, app: app) { return true }
        if await SelectionDebug.run(command, app: app) { return true }
        if await SidebarGhostDebug.run(command, app: app) { return true }
        if await SidebarTableDebug.run(command) { return true }
        if await T3Debug.run(command) { return true }
        if await ThreadDebug.run(command, app: app) { return true }
        if await SettingsDebug.run(command) { return true }
        if command == "dock-menu" {
            await app.loadProjectState()
            let menu = DockMenu.make(store: app.store, hub: app.hub, poller: app.poller, inbox: app.inbox)
            for item in menu.items { print(item.isSeparatorItem ? "---" : item.isSectionHeader ? "[\(item.title)]" : item.title) }
            return true
        }
        guard command == "claude-health" else { return false }
        await ClaudeHealthDebug.run(hub: app.hub)
        return true
    }

    static func parseTarget(_ string: String) -> ReviewTarget? {
        if string.hasPrefix("trial:") { return .trial(String(string.dropFirst("trial:".count))) }
        guard string.hasPrefix("pr:") else { return nil }
        return PullRequestRef.parse(String(string.dropFirst("pr:".count))).map(ReviewTarget.pullRequest)
    }

    /// The target after `prefix`, when `command` starts with it.
    static func target(in command: String, after prefix: String) -> ReviewTarget? {
        guard command.hasPrefix(prefix) else { return nil }
        return parseTarget(String(command.dropFirst(prefix.count)))
    }
}
