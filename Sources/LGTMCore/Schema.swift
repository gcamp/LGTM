import Foundation

/// The database schema, versioned by `PRAGMA user_version`: migration N moves version N to N + 1.
/// Forward-only, so never edit one that shipped; add the next.
enum Schema {
    static let migrations: [String] = [version1, version2, version3, version4, version5, version6, version7, version8, version9, version10, version11, version12, version13, version14, version15, version16, version17, version18, version19, version20]

    /// What `lgtm trial publish` asks the app to publish. `started_at` is NULL until the app takes it, `outcome` until it ends.
    private static let version20 = """
        CREATE TABLE IF NOT EXISTS publish_requests (
            id TEXT PRIMARY KEY,
            trial TEXT NOT NULL,
            as_is INTEGER NOT NULL,
            requested_at REAL NOT NULL,
            started_at REAL,
            outcome TEXT
        );
        """

    /// Whether the feedback left on a PR at `feedback_at` needs the user, as Claude or the user judged; newer feedback is judged anew.
    private static let version19 = """
        CREATE TABLE IF NOT EXISTS my_turn_verdicts (
            pull_request TEXT PRIMARY KEY,
            feedback_at REAL NOT NULL,
            needs_user INTEGER NOT NULL
        );
        """

    /// The T3 thread that wrote the branch, and its Claude session, which a published trial hands to its PR.
    private static let version18 = """
        ALTER TABLE trials ADD COLUMN thread_id TEXT;
        ALTER TABLE pull_requests ADD COLUMN thread_id TEXT;
        ALTER TABLE pull_requests ADD COLUMN session_id TEXT;
        """

    /// Notes for the user, never published; a trial's move to its PR.
    private static let version17 = """
        ALTER TABLE trials ADD COLUMN notes TEXT;
        ALTER TABLE pull_requests ADD COLUMN notes TEXT;
        """

    /// The other reviews a run works on besides `target`, NULL when there are none.
    private static let version16 = "ALTER TABLE quick_action_runs ADD COLUMN also_targets TEXT;"

    /// Groups follow their members' project instead of storing one. Nothing wrote these tables since version 14.
    private static let version15 = """
        DROP TABLE IF EXISTS review_group_members;
        DROP TABLE IF EXISTS review_groups;
        CREATE TABLE review_groups (id TEXT PRIMARY KEY, name TEXT NOT NULL);
        CREATE TABLE review_group_members (
            member TEXT PRIMARY KEY,
            group_id TEXT NOT NULL REFERENCES review_groups(id) ON DELETE CASCADE
        );
        """

    // Retire group maintenance while preserving data written by version 13.
    private static let version14 = "DROP TRIGGER IF EXISTS remove_group_trial;"

    private static let version13 = """
        CREATE TABLE IF NOT EXISTS review_groups (
            id TEXT PRIMARY KEY, name TEXT NOT NULL,
            project_id TEXT REFERENCES projects(id) ON DELETE SET NULL
        );
        CREATE TABLE IF NOT EXISTS review_group_members (
            member TEXT PRIMARY KEY,
            group_id TEXT NOT NULL REFERENCES review_groups(id) ON DELETE CASCADE
        );
        CREATE TRIGGER IF NOT EXISTS remove_group_trial AFTER DELETE ON trials BEGIN
            DELETE FROM review_group_members WHERE member = OLD.id;
            DELETE FROM review_groups WHERE id NOT IN (SELECT group_id FROM review_group_members);
        END;
        """

    /// A trial's `TrialPriority`, NULL when nobody set one.
    private static let version12 = "ALTER TABLE trials ADD COLUMN priority TEXT;"

    /// Phone actions the Mac has taken, so a replayed or retried one never runs twice, with the result it got.
    private static let version11 = """
        CREATE TABLE IF NOT EXISTS remote_actions (
            id TEXT PRIMARY KEY,
            received_at REAL NOT NULL,
            result TEXT
        );
        """

    /// Preserve the old undismissed "Claude replied" counts without resurfacing older history.
    private static let version10 = """
        CREATE TABLE IF NOT EXISTS reply_reads (
            review_key TEXT PRIMARY KEY COLLATE NOCASE REFERENCES reviews(review_key) ON DELETE CASCADE,
            through_id INTEGER NOT NULL
        );
        WITH ordered AS (
            SELECT review_key, id, row_number() OVER (PARTITION BY review_key ORDER BY id) AS position
            FROM replies
        )
        INSERT OR IGNORE INTO reply_reads (review_key, through_id)
        SELECT review_key, max(id) FROM ordered JOIN reviews USING (review_key)
        WHERE CASE WHEN json_valid(delivery) THEN
            coalesce(json_extract(delivery, '$.dismissed'), 0) OR json_extract(delivery, '$.route') = 'clipboard'
            OR position <= coalesce(json_extract(delivery, '$.replyCountAtSend'), position)
        ELSE 1 END
        GROUP BY review_key;
        """

    private static let version9 = "ALTER TABLE quick_action_runs ADD COLUMN verification TEXT;"

    static func migrate(_ db: Database) throws {
        // Read the version inside the write transaction, so the app and the CLI opening a new file can't both migrate it.
        try db.transaction {
            let current = try db.userVersion
            guard current <= migrations.count else {
                throw DatabaseError(code: 0, message: "\(db.path) has schema version \(current), newer than this build knows (\(migrations.count))")
            }
            for version in current..<migrations.count {
                try db.executeScript(migrations[version])
                try db.executeScript("PRAGMA user_version = \(version + 1)")
            }
        }
    }

    private static let version1 = """
        CREATE TABLE projects (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            created_at REAL NOT NULL,
            archived INTEGER NOT NULL DEFAULT 0
        );
        -- Sessions, trial ids, PR keys ("owner/name#n", lowercased) and keys moved out, in the order they joined.
        CREATE TABLE project_members (
            project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
            kind TEXT NOT NULL CHECK (kind IN ('session', 'trial', 'pullRequest', 'detached')),
            member TEXT NOT NULL,
            UNIQUE (project_id, kind, member)
        );
        CREATE INDEX project_members_by_member ON project_members(kind, member);

        CREATE TABLE trials (
            id TEXT PRIMARY KEY,
            repo_path TEXT NOT NULL,
            worktree_path TEXT NOT NULL,
            branch TEXT NOT NULL,
            base_ref TEXT NOT NULL,
            title TEXT NOT NULL,
            body TEXT NOT NULL,
            session_id TEXT,
            draft_pr_number INTEGER,
            draft_pr_repo TEXT,
            reviewed_head TEXT,
            project_id TEXT REFERENCES projects(id) ON DELETE SET NULL,
            created_at REAL NOT NULL,
            reviewers TEXT,
            suggested_reviewers TEXT
        );
        CREATE INDEX trials_by_session ON trials(session_id);

        -- Keyed like the old files ("trial_<id>", "owner_name_<n>"), case-insensitively as they were on disk.
        CREATE TABLE reviews (
            review_key TEXT PRIMARY KEY COLLATE NOCASE,
            comments TEXT NOT NULL DEFAULT '[]',
            overall_comment TEXT NOT NULL DEFAULT '',
            follow_ups TEXT NOT NULL DEFAULT '[]',
            next_comment_number INTEGER NOT NULL DEFAULT 1,
            delivery TEXT,
            last_sent_message TEXT,
            last_sent_at REAL
        );
        CREATE TABLE replies (
            id INTEGER PRIMARY KEY,
            review_key TEXT NOT NULL COLLATE NOCASE REFERENCES reviews(review_key) ON DELETE CASCADE,
            comment_id TEXT,
            body TEXT NOT NULL,
            commits TEXT NOT NULL DEFAULT '[]',
            created_at REAL
        );
        CREATE INDEX replies_by_review ON replies(review_key);

        CREATE TABLE pull_requests (
            repo TEXT NOT NULL COLLATE NOCASE,
            number INTEGER NOT NULL,
            reviewed_head TEXT,
            title TEXT,
            body TEXT,
            conversation_seen_at REAL,
            reviewers TEXT,
            PRIMARY KEY (repo, number)
        );
        CREATE TABLE handled_reviews (
            pull_request TEXT PRIMARY KEY,
            review_submitted_at REAL,
            head_oid TEXT,
            handled_at REAL NOT NULL
        );
        CREATE TABLE snoozes (
            item_key TEXT PRIMARY KEY,
            wake_at REAL,
            blocker_repo TEXT,
            blocker_number INTEGER,
            note TEXT,
            snoozed_at REAL NOT NULL,
            seen_updated_at REAL,
            seen_checks_failed INTEGER,
            woke_at REAL
        );
        CREATE TABLE inbox_done (
            thread_id TEXT PRIMARY KEY,
            updated_at REAL NOT NULL
        );
        CREATE TABLE quick_action_runs (
            job_id TEXT PRIMARY KEY,
            session_id TEXT,
            action TEXT NOT NULL,
            target TEXT NOT NULL,
            title TEXT NOT NULL,
            url TEXT,
            directory TEXT NOT NULL,
            session_directory TEXT,
            project_id TEXT,
            started_at REAL NOT NULL,
            phase TEXT NOT NULL,
            finished_at REAL,
            dismissed INTEGER
        );
        CREATE TABLE repo_paths (
            repo TEXT PRIMARY KEY,
            path TEXT NOT NULL
        );
        CREATE TABLE dismissed_suggestions (
            session_id TEXT PRIMARY KEY
        );
        """

    /// A snooze can wait on a trial with no PR yet; publishing the trial moves it to the PR.
    private static let version2 = """
        ALTER TABLE snoozes ADD COLUMN blocker_trial TEXT;
        """

    /// What the UI waited on GitHub for, and the `gh` calls spent per hour, so prefetching can be tuned.
    private static let version3 = """
        -- Each time a view needed GitHub data: ready, loaded after a wait, failed, or left before it came.
        CREATE TABLE ui_waits (
            id INTEGER PRIMARY KEY,
            surface TEXT NOT NULL,
            subject TEXT NOT NULL,
            started_at REAL NOT NULL,
            seconds REAL NOT NULL,
            outcome TEXT NOT NULL,
            source TEXT
        );
        CREATE INDEX ui_waits_by_time ON ui_waits(started_at);
        CREATE TABLE github_requests (
            hour REAL NOT NULL,
            surface TEXT NOT NULL,
            purpose TEXT NOT NULL,
            count INTEGER NOT NULL,
            PRIMARY KEY (hour, surface, purpose)
        );
        """

    /// The app that runs a quick action's session: NULL for Claude Code, which ran every run before, or "t3".
    private static let version4 = """
        ALTER TABLE quick_action_runs ADD COLUMN agent_app TEXT;
        """

    /// PR keys become `PullRequestRef.key`, lowercased; when two casings of one PR collide, the most recent row stays.
    private static let version5 = """
        -- Trial ids, the other snooze keys, never hold "#".
        DELETE FROM snoozes WHERE item_key LIKE '%#%' AND EXISTS (
            SELECT 1 FROM snoozes AS other
            WHERE lower(other.item_key) = lower(snoozes.item_key) AND other.rowid <> snoozes.rowid
                AND (other.snoozed_at > snoozes.snoozed_at OR (other.snoozed_at = snoozes.snoozed_at AND other.rowid > snoozes.rowid)));
        UPDATE snoozes SET item_key = lower(item_key) WHERE item_key LIKE '%#%';
        DELETE FROM handled_reviews WHERE EXISTS (
            SELECT 1 FROM handled_reviews AS other
            WHERE lower(other.pull_request) = lower(handled_reviews.pull_request) AND other.rowid <> handled_reviews.rowid
                AND (other.handled_at > handled_reviews.handled_at
                    OR (other.handled_at = handled_reviews.handled_at AND other.rowid > handled_reviews.rowid)));
        UPDATE handled_reviews SET pull_request = lower(pull_request);
        """

    /// What left the sidebar lately, for the History window: threads marked done, PRs that closed, trials that went.
    private static let version6 = """
        -- `PullRequestRef.key` for a PR or a thread about one, "thread:<id>" for other threads, "trial:<id>" for a trial.
        CREATE TABLE IF NOT EXISTS history (
            item_key TEXT PRIMARY KEY,
            kind TEXT NOT NULL,
            title TEXT NOT NULL,
            repo TEXT,
            number INTEGER,
            url TEXT,
            thread_id TEXT,
            branch TEXT,
            worktree_path TEXT,
            done_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS history_by_time ON history(done_at);
        """

    /// A snooze can wait on several PRs: "Owner/Name#n" per line replaces the single blocker's two columns.
    private static let version7 = """
        ALTER TABLE snoozes ADD COLUMN blockers TEXT;
        UPDATE snoozes SET blockers = blocker_repo || '#' || blocker_number WHERE blocker_repo IS NOT NULL AND blocker_number IS NOT NULL;
        ALTER TABLE snoozes DROP COLUMN blocker_repo;
        ALTER TABLE snoozes DROP COLUMN blocker_number;
        """

    /// Awaiting-review PRs the user marked as theirs to move, and the head commit then: a push takes the mark away.
    private static let version8 = """
        CREATE TABLE IF NOT EXISTS my_turn_marks (
            pull_request TEXT PRIMARY KEY,
            head_oid TEXT,
            marked_at REAL NOT NULL
        );
        """
}
