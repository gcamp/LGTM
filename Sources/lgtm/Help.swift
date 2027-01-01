/// `--help` for each command.
enum Help {
    static let main = """
        lgtm: registers Claude's local trials, projects and review replies with the LGTM app.

        Usage:
          lgtm trial register      Register the current branch as a trial for review
          lgtm trial update <id>   Change a trial's title, body, base, GitHub draft, priority or notes
          lgtm trial list          List registered trials
          lgtm trial delete <id>   Remove a trial from LGTM, e.g. after deleting its branch
          lgtm trial publish <id>  Open a trial's PR on GitHub, when the user asks for it
          lgtm trial snooze <id>   Hide a trial until PRs or another trial merge, or until a date
          lgtm trial unsnooze <id> Bring a snoozed trial back
          lgtm pr snooze <pr>      Hide a published PR the same way
          lgtm pr unsnooze <pr>    Bring a snoozed PR back
          lgtm project find        Find the project of a session or PR
          lgtm project create      Start a project
          lgtm project join <id>   Add sessions, trials and PRs to a project
          lgtm project leave <id>  Take sessions, trials and PRs out of a project
          lgtm project notes <id>  Print the path of a project's NOTES.md
          lgtm group list          List the groups of reviews that ship together
          lgtm group create        Group trials and PRs with one goal
          lgtm group add <id>      Add trials and PRs to a group
          lgtm group delete <id>   Ungroup reviews, leaving them where they are
          lgtm reply <review-key>  Answer a comment of a review sent from LGTM
          lgtm waits               How long the app waited on GitHub, and the requests it spent

        Every command prints JSON (except `project notes`) and exits non-zero with a message on stderr when it fails.
        Run `lgtm <command> --help` for its options. State lives in ~/Library/Application Support/LGTM ($LGTM_HOME overrides).
        """

    static let trial = """
        Usage: lgtm trial <register|update|list|delete|publish|snooze|unsnooze> [options]
        Run `lgtm trial <command> --help` for each command's options.
        """

    static let trialRegister = """
        Usage: lgtm trial register --title <title> --body-file <path|-> [options]

        Registers the branch checked out in the current directory as a trial and prints it, with a `url` that opens it
        in LGTM. Rerunning it updates the record but keeps its creation date, reviewed commit, project and the reviewers
        the user picked. The trial then joins the project of its session, else the project of the PR given with
        --follows.

          --title <title>            The PR title (required the first time)
          --body-file <path|->       The PR body, from a file or stdin; --body <text> passes it inline
          --base <ref>               What the PR would merge into (default: the one registered before, else origin's default
                                     branch, e.g. origin/main). The branch of another trial or PR stacks it on that one
          --draft-pr <n|owner/name#n>  The GitHub draft this branch already has
          --follows <owner/name#n>   The PR this branch follows up, to join its project
          --suggest <login[: reason]>…  Reviewers to suggest, each with a one-line reason
          --priority <level>         How much it matters: critical, high, medium or low
          --notes-file <path|->      Notes for the user alone, shown in LGTM and never published, e.g. how it merges with
                                     other trials; --notes <text> passes them inline
          --session <id>             The Claude Code session (default: $CLAUDE_CODE_SESSION_ID)
          --worktree <path>          The checkout to register (default: the current directory)
          --branch <name>            The branch (default: the one checked out)
          --json <path|->            The same fields as a JSON object (title, body, base, draftPR, follows,
                                     suggestedReviewers [{login, reason}], session, worktree, branch, priority, notes);
                                     options win
        """

    static let trialUpdate = """
        Usage: lgtm trial update <id> [--title <title>] [--body-file <path|-> | --body <text>] [--base <ref>]
                                      [--draft-pr <n|owner/name#n>] [--priority <level>] [--notes-file <path|-> | --notes <text>]

        Changes the trial's title, body, base, linked GitHub draft, priority or notes and prints it.
          --base <ref>                 What the PR would merge into; another trial's branch stacks it on that trial
          --draft-pr <n|owner/name#n>  The GitHub draft this branch has, to link the trial to it
          --priority <level>           critical, high, medium or low; none clears it
          --notes-file <path|->        Notes for the user alone, never published; empty clears them
        """

    static let waits = """
        Usage: lgtm waits [--days <n>] [--slowest <n>]

        Prints, per thing the app loads from GitHub, how often a view found it already loaded, how long the rest waited
        and the `gh` API calls spent on it by purpose (view, prefetch, poll). A wait that began while a prefetch or poll
        was already loading counts in waitedOnPrefetch: prefetched, but too late. Kept for 30 days.
          --days <n>      How far back to look, 7 by default
          --slowest <n>   How many of the longest waits to list, 10 by default
        """

    static let trialList = """
        Usage: lgtm trial list [--session <id>] [--loose]

        Prints the registered trials, newest first.
          --session <id>   Only the trials this Claude Code session registered
          --loose          Only the trials in no project
        """

    static let trialDelete = """
        Usage: lgtm trial delete <id>

        Removes the trial from LGTM, as the app's Discard does, and prints the removed record. It leaves git alone:
        delete the branch and worktree yourself if they should go too.
        """

    static let trialPublish = """
        Usage: lgtm trial publish <id> [--as-is]

        Publishes the trial as the app's Publish button does, and prints its PR with a `url` that opens it in LGTM. Run it
        only when the user asked to publish this trial. LGTM has Claude remove internal references from what the PR says,
        pushes the branch, opens the PR (or marks its draft ready), asks the picked reviewers and adds it to its stack. The
        trial then becomes the PR.

        LGTM must be running. It takes a minute or more, so allow for a long timeout; if the command is cut short, LGTM
        carries on, and running it again waits for the same publish or prints its PR. Publish a stack from the bottom.
        `warning` is what needs a look in a PR that did go out: tell the user.
          --as-is    Skip Claude's cleanup, only if it failed and the user agrees
        """

    static let trialSnooze = """
        Usage: lgtm trial snooze <id> (--until-pr <ref>… | --until-trial <id> | --until <date>) [--note <text>]

        Snoozes the trial in LGTM, as the app's Snooze does, and prints the snooze. Rerunning it replaces the snooze.
        \(snoozeOptions)
        """

    static let prSnooze = """
        Usage: lgtm pr snooze <pr> (--until-pr <ref>… | --until-trial <id> | --until <date>) [--note <text>]

        Snoozes a published PR in LGTM, as the app's Snooze does, and prints the snooze. <pr> is owner/repo#n or a PR
        link, or repo#n or #n inside a checkout of its repo. Rerunning it replaces the snooze.
        \(snoozeOptions)
        """

    static let prUnsnooze = """
        Usage: lgtm pr unsnooze <pr>

        Removes the PR's snooze and prints it as {"snoozed": false}. Safe to rerun.
        """

    static let pr = """
        Usage: lgtm pr <snooze|unsnooze> [options]
        Run `lgtm pr <command> --help` for each command's options.
        """

    private static let snoozeOptions = """
          --until-pr <ref>…     Wakes once all those PRs merge or close: owner/repo#n, repo#n, #n or PR links, repeated
                                or comma-separated
          --until-trial <id>    Wakes when that trial's PR merges or closes, once it's published from LGTM; also wakes
                                if that trial is discarded unpublished
          --until <date>        Wakes at an ISO 8601 time, e.g. 2026-12-15T09:00 (local) or with an offset
          --note <text>         Why it waits, shown on the row and in the wake notification
        """

    static let trialUnsnooze = """
        Usage: lgtm trial unsnooze <id>

        Removes the trial's snooze and prints it as {"snoozed": false}. Safe to rerun.
        """

    static let project = """
        Usage: lgtm project <find|create|join|leave|notes> [options]
        Run `lgtm project <command> --help` for each command's options.
        """

    static let projectFind = """
        Usage: lgtm project find [--session <id>] [--pr <owner/name#n>]

        Prints the project the session works in, else the one holding the PR, else null.
          --session <id>   The Claude Code session (default: $CLAUDE_CODE_SESSION_ID)
          --pr <key>       A PR as owner/name#n
        """

    static let projectCreate = """
        Usage: lgtm project create --name <name> [--id <slug>]

        Creates the project with a NOTES.md holding its name as a heading, and prints it with a `url` that opens it in
        LGTM. The id defaults to a slug of the name; an --id that is taken is an error. Add members with
        `lgtm project join`.
        """

    static let projectJoin = """
        Usage: lgtm project join <id> [--session <id>…] [--trial <id>…] [--pr <owner/name#n>…]

        Adds the sessions, trials and PRs to the project and prints it; joined trials are tagged with it. Safe to rerun.
          --session <id>…  Sessions (default: $CLAUDE_CODE_SESSION_ID)
          --trial <id>…    Registered trials
          --pr <key>…      PRs as owner/name#n
        """

    static let projectLeave = """
        Usage: lgtm project leave <id> [--session <id>…] [--trial <id>…] [--pr <owner/name#n>…]

        Undoes `join`: takes the sessions, trials and PRs out of the project and prints it. Removed trials lose their
        project tag, and the project's sessions stop pulling them back in. Members it doesn't hold are ignored.
          --session <id>…  Sessions (default: $CLAUDE_CODE_SESSION_ID, only when no --trial or --pr is given)
          --trial <id>…    Registered trials
          --pr <key>…      PRs as owner/name#n
        """

    static let group = """
        Usage: lgtm group <list|create|add|delete> [options]
        Run `lgtm group <command> --help` for each command's options.
        """

    static let groupList = """
        Usage: lgtm group list

        Prints the groups, oldest first, with their members: trial ids and PRs as owner/name#n.
        """

    static let groupCreate = """
        Usage: lgtm group create --name <name> [--trial <id>…] [--pr <owner/name#n>…] [--project <id>]

        Groups reviews that have one goal and must ship together, and prints the group. It needs two or more, none in
        another group, and all in one project or all in none.
          --name <name>    What the group ships, short enough for the sidebar
          --trial <id>…    Registered trials
          --pr <key>…      Open PRs as owner/name#n
          --project <id>   Move the members into this project first
        """

    static let groupAdd = """
        Usage: lgtm group add <id> [--trial <id>…] [--pr <owner/name#n>…]

        Adds reviews after the group's own, trials before PRs, and prints the group. They follow the rules of
        `lgtm group create`: none in another group, and all in the group's project, or in none like the group.
        Safe to rerun.
          --trial <id>…    Registered trials
          --pr <key>…      Open PRs as owner/name#n
        """

    static let groupDelete = """
        Usage: lgtm group delete <id>

        Removes the group and prints it. Its trials and PRs stay, in the project they are in.
        """

    static let projectNotes = """
        Usage: lgtm project notes <id>

        Prints the path of the project's NOTES.md, which sessions read first and update before they finish.
        """

    static let reply = """
        Usage: lgtm reply <review-key> (--comment <id> | --overall) (--body-file <path|-> | --body <text>) [--commit <sha>…]

        Answers one comment of a review sent from LGTM; the app shows the answer under it. <review-key> and the comment
        ids (c1, c2…) are in the review message.
          --comment <id>    The comment answered, e.g. c1
          --overall         An answer to the review as a whole
          --body-file <path|->  The answer in markdown, from a file or stdin; --body <text> passes it inline
          --commit <sha>…   Commits that address it
        """
}
