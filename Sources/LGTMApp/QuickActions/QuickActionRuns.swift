import Foundation

/// The `quick_action_runs` table, oldest first. `target` is NOT NULL, so a run on no review stores "".
enum QuickActionRuns {
    static func load(in db: Database = .shared) -> [QuickActionRun] {
        ((try? db.query("SELECT * FROM quick_action_runs ORDER BY rowid")) ?? []).compactMap(run)
    }

    static func save(_ runs: [QuickActionRun], in db: Database = .shared) {
        do {
            try db.transaction {
                try db.execute("DELETE FROM quick_action_runs")
                for run in runs {
                    try db.execute(
                        """
                        INSERT OR REPLACE INTO quick_action_runs (job_id, session_id, action, target, title, url, directory,
                            session_directory, project_id, started_at, phase, finished_at, dismissed, agent_app, also_targets)
                        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                        run.jobId, run.sessionId, run.action.rawValue, try run.target.map { try StateCoding.json($0) } ?? "", run.title,
                        run.url?.absoluteString, run.directory, run.sessionDirectory, run.projectId, run.startedAt,
                        run.phase.rawValue, run.finishedAt, run.dismissed, run.app?.rawValue,
                        try run.alsoTargets.map { try StateCoding.json($0) })
                }
            }
        } catch {
            NSLog("LGTM: couldn't save the quick action runs: \(error)")
        }
    }

    private static func run(_ row: Row) -> QuickActionRun? {
        guard let jobId = row.string("job_id"), let action = row.string("action").flatMap(QuickAction.init(rawValue:)),
              let phase = row.string("phase").flatMap(QuickActionRun.Phase.init(rawValue:))
        else { return nil }
        let target = row.json(ReviewTarget.self, "target")
        guard target != nil || row.string("target") == "" else { return nil }
        return QuickActionRun(
            jobId: jobId, sessionId: row.string("session_id"), action: action, target: target, title: row.string("title") ?? "",
            url: row.string("url").flatMap(URL.init(string:)), directory: row.string("directory") ?? "",
            sessionDirectory: row.string("session_directory"), projectId: row.string("project_id"),
            startedAt: row.date("started_at") ?? .distantPast, phase: phase, finishedAt: row.date("finished_at"),
            dismissed: row.bool("dismissed"), app: row.string("agent_app").flatMap(AgentApp.init(rawValue:)),
            alsoTargets: row.json([ReviewTarget].self, "also_targets"))
    }
}
