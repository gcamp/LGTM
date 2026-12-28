import Foundation

/// Every environment variable a debug run reads. `LGTM_DEBUG` names the command (see `DebugCommands`); the others tune
/// it. `LGTM_HOME`, read by LGTMCore, points the run at a copy of the state; commands that write need it.
enum DebugEnvironment {
    private static let values = ProcessInfo.processInfo.environment

    /// LGTM_DEBUG: the command to run instead of launching normally.
    static var command: String? { values["LGTM_DEBUG"] }
    /// LGTM_HOME is set, so writes land in a copy rather than the real database.
    static var usesCopy: Bool { values["LGTM_HOME"] != nil }

    // MARK: - Snapshots

    /// LGTM_DEBUG_WIDTH=<pt>: the main window's width, e.g. 1000 for its minimum.
    static var width: Double { number("LGTM_DEBUG_WIDTH") ?? 1500 }
    /// LGTM_DEBUG_HEIGHT=<pt>: the main window's height, e.g. 2400 to see a project's long notes whole.
    static var height: Double { number("LGTM_DEBUG_HEIGHT") ?? 920 }
    /// LGTM_DEBUG_COMMENT=<text>: the comment typed on a trial's diff.
    static var comment: String { values["LGTM_DEBUG_COMMENT"] ?? "Simulated comment" }
    /// LGTM_DEBUG_FIND=<text>: a review snapshot also finds <text>, steps to the next comment and folds a file with Space.
    static var find: String? { values["LGTM_DEBUG_FIND"] }
    /// LGTM_DEBUG_EXPAND=1: unfolds every long body in the Conversation view.
    static var expandsConversation: Bool { flag("LGTM_DEBUG_EXPAND") }
    /// LGTM_DEBUG_SCROLL=<px>: scrolls the Conversation view before its snapshot.
    static var scroll: String? { values["LGTM_DEBUG_SCROLL"] }
    /// LGTM_DEBUG_STACK=1: opens the header's stack menu before a review's snapshot.
    static var opensStackMenu: Bool { flag("LGTM_DEBUG_STACK") }
    /// LGTM_DEBUG_WEBPANE=1: also opens the timeline's first GitHub link over the review.
    static var opensWebPane: Bool { flag("LGTM_DEBUG_WEBPANE") }
    /// LGTM_DEBUG_DESTINATION=1: a PR snapshot also types a comment and renders the send UI for Claude and for GitHub,
    /// then dry-runs the GitHub review. Needs LGTM_HOME.
    static var snapshotsDestinations: Bool { flag("LGTM_DEBUG_DESTINATION") }
    /// LGTM_DEBUG_HANDLE=1: toggles a changes-requested PR's handled mark and renders it again. Needs LGTM_HOME.
    static var togglesHandled: Bool { flag("LGTM_DEBUG_HANDLE") }
    /// LGTM_DEBUG_FILTER=needs-me, or comma-separated statuses: filters a project snapshot's sidebar.
    static var filter: String? { values["LGTM_DEBUG_FILTER"] }
    /// LGTM_DEBUG_SEARCH=<text>: types <text> in a project snapshot's sidebar search.
    static var search: String? { values["LGTM_DEBUG_SEARCH"] }
    /// LGTM_DEBUG_NO_INBOX=1: hides the inbox so a project snapshot's projects fit.
    static var hidesInbox: Bool { flag("LGTM_DEBUG_NO_INBOX") }
    /// LGTM_DEBUG_SNOOZE=1: a project snapshot also renders hover controls and the snooze picker's modes.
    static var snapshotsSnooze: Bool { flag("LGTM_DEBUG_SNOOZE") }
    /// LGTM_DEBUG_ACCEPT=1: accepts every project suggestion before printing or rendering. Needs LGTM_HOME.
    static var acceptsSuggestions: Bool { flag("LGTM_DEBUG_ACCEPT") }
    /// LGTM_DEBUG_QUERY=<text>: what the reviewer search types.
    static var reviewerQuery: String? { values["LGTM_DEBUG_QUERY"] }

    /// LGTM_DEBUG_ROUNDS=<n>: how many times `bench:selection` walks the projects, or how many threads
    /// `bench:inbox-done` marks (default 3).
    static var rounds: Int { number("LGTM_DEBUG_ROUNDS").map(Int.init) ?? 3 }
    /// LGTM_DEBUG_SEED=<n>: the first random walk `sidebar-ghosts` takes (default 1); LGTM_DEBUG_ROUNDS is how many.
    static var seed: Int { number("LGTM_DEBUG_SEED").map(Int.init) ?? 1 }
    /// LGTM_DEBUG_FROM=project or review: `bench:selection` times only projects selected after that; both by default.
    static var benchFrom: String { values["LGTM_DEBUG_FROM"] ?? "both" }

    /// LGTM_DEBUG_LIVE=<owner/name>: the throwaway repo `live-actions` writes to; unset, it writes nowhere.
    static var liveActionsRepo: String? { values["LGTM_DEBUG_LIVE"].flatMap { $0.contains("/") ? $0 : nil } }

    // MARK: - Delivery and quick actions

    /// LGTM_DEBUG_SEND=1 prints the review a snapshot would send; =live really delivers it.
    static var send: String? { values["LGTM_DEBUG_SEND"] }
    /// LGTM_DEBUG_WAIT=<s>: how long to wait for Claude's replies, or for a quick action to finish.
    static var wait: Double? { number("LGTM_DEBUG_WAIT") }
    /// LGTM_DEBUG_FOLLOWUP=<text>: after the replies, answers the first thread with this.
    static var followUp: String? { values["LGTM_DEBUG_FOLLOWUP"] }
    /// LGTM_DEBUG_PROMPT=<text>: a quick action's instructions.
    static var prompt: String? { values["LGTM_DEBUG_PROMPT"] }
    /// LGTM_DEBUG_MODEL=<model>: the model a quick-action end-to-end run uses (default haiku).
    static var model: String? { values["LGTM_DEBUG_MODEL"] }
    /// LGTM_DEBUG_AGENT_APP=claude or t3: the app a quick-action end-to-end run starts in (default: the setting).
    static var agentApp: AgentApp? { values["LGTM_DEBUG_AGENT_APP"].flatMap(AgentApp.init(rawValue:)) }

    private static func flag(_ name: String) -> Bool {
        values[name] == "1"
    }

    private static func number(_ name: String) -> Double? {
        values[name].flatMap(Double.init)
    }
}
