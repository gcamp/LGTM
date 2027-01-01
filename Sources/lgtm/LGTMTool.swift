import Foundation
import LGTMCore

@main
enum LGTMTool {
    static func main() async {
        let tool = Tool(
            environment: ProcessInfo.processInfo.environment, directory: FileManager.default.currentDirectoryPath, input: .standard)
        let result = await tool.run(Array(CommandLine.arguments.dropFirst()))
        if !result.output.isEmpty { print(result.output) }
        if let error = result.error { FileHandle.standardError.write(Data("lgtm: \(error)\n".utf8)) }
        exit(result.status)
    }
}

/// Where `--body-file -` and `--json -` read from.
enum Input {
    case standard
    case text(String)

    func read() -> String {
        switch self {
        case .standard: String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
        case .text(let text): text
        }
    }
}

/// What a run prints and its exit status: 0, 1 when the command failed, 2 when it was called wrong.
struct ToolResult: Equatable {
    var output = ""
    var error: String?
    var status: Int32 = 0
}

/// Parses and runs one `lgtm` command line against a database.
struct Tool {
    var environment: [String: String]
    var directory: String
    var input: Input
    /// Opened on first use, so `--help` works without one.
    var database: Database?
    /// How long `trial publish` waits for the app to take the request, then for it to finish.
    var pickupTimeout: Duration = .seconds(10)
    var publishTimeout: Duration = .seconds(15 * 60)

    private var session: String? {
        environment["CLAUDE_CODE_SESSION_ID"].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The T3 Code thread the calling session runs in, which T3 sets.
    private var thread: String? {
        environment["T3CODE_THREAD_ID"].flatMap { $0.isEmpty ? nil : $0 }
    }

    func run(_ args: [String]) async -> ToolResult {
        do {
            return ToolResult(output: try await dispatch(args))
        } catch let error as UsageError {
            return ToolResult(error: "\(error.message)\nSee `lgtm --help`.", status: 2)
        } catch {
            return ToolResult(error: String(describing: error), status: 1)
        }
    }

    private func dispatch(_ args: [String]) async throws -> String {
        let wantsHelp = args.contains("--help") || args.contains("-h")
        let words = args.prefix { !$0.hasPrefix("-") }
        switch (words.first, words.dropFirst().first) {
        case (nil, _), ("help", _): return Help.main
        case ("trial", nil): return Help.trial
        case ("project", nil): return Help.project
        case ("group", nil): return Help.group
        case ("pr", nil): return Help.pr
        case ("trial", "register"): return wantsHelp ? Help.trialRegister : try await register(Array(args.dropFirst(2)))
        case ("trial", "update"): return wantsHelp ? Help.trialUpdate : try updateTrial(Array(args.dropFirst(2)))
        case ("trial", "list"): return wantsHelp ? Help.trialList : try listTrials(Array(args.dropFirst(2)))
        case ("trial", "delete"): return wantsHelp ? Help.trialDelete : try deleteTrial(Array(args.dropFirst(2)))
        case ("trial", "publish"): return wantsHelp ? Help.trialPublish : try await publishTrial(Array(args.dropFirst(2)))
        case ("trial", "snooze"): return wantsHelp ? Help.trialSnooze : try snoozeTrial(Array(args.dropFirst(2)))
        case ("trial", "unsnooze"): return wantsHelp ? Help.trialUnsnooze : try unsnoozeTrial(Array(args.dropFirst(2)))
        case ("pr", "snooze"): return wantsHelp ? Help.prSnooze : try await snoozePR(Array(args.dropFirst(2)))
        case ("pr", "unsnooze"): return wantsHelp ? Help.prUnsnooze : try await unsnoozePR(Array(args.dropFirst(2)))
        case ("project", "find"): return wantsHelp ? Help.projectFind : try findProject(Array(args.dropFirst(2)))
        case ("project", "create"): return wantsHelp ? Help.projectCreate : try createProject(Array(args.dropFirst(2)))
        case ("project", "join"): return wantsHelp ? Help.projectJoin : try joinProject(Array(args.dropFirst(2)))
        case ("project", "leave"): return wantsHelp ? Help.projectLeave : try leaveProject(Array(args.dropFirst(2)))
        case ("project", "notes"): return wantsHelp ? Help.projectNotes : try projectNotes(Array(args.dropFirst(2)))
        case ("group", "list"): return wantsHelp ? Help.groupList : try listGroups(Array(args.dropFirst(2)))
        case ("group", "create"): return wantsHelp ? Help.groupCreate : try createGroup(Array(args.dropFirst(2)))
        case ("group", "add"): return wantsHelp ? Help.groupAdd : try addToGroup(Array(args.dropFirst(2)))
        case ("group", "delete"): return wantsHelp ? Help.groupDelete : try deleteGroup(Array(args.dropFirst(2)))
        case ("reply", _): return wantsHelp ? Help.reply : try reply(Array(args.dropFirst()))
        case ("waits", _): return wantsHelp ? Help.waits : try waits(Array(args.dropFirst()))
        default: throw UsageError("Unknown command `lgtm \(words.joined(separator: " "))`")
        }
    }

    private func openDatabase() throws -> Database {
        try database ?? Database.open()
    }

    // MARK: - Trials

    /// The fields `--json` accepts, named like the options.
    struct RegisterInput: Decodable {
        var title: String?
        var body: String?
        var base: String?
        var draftPR: String?
        var follows: String?
        var suggestedReviewers: [SuggestedReviewer]?
        var session: String?
        var worktree: String?
        var branch: String?
        var priority: String?
        var notes: String?

        private enum CodingKeys: String, CodingKey {
            case title, body, base, draftPR, follows, suggestedReviewers, session, worktree, branch, priority, notes
        }

        init() {}

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            title = try container.decodeIfPresent(String.self, forKey: .title)
            body = try container.decodeIfPresent(String.self, forKey: .body)
            base = try container.decodeIfPresent(String.self, forKey: .base)
            // A number or "owner/name#n".
            if let number = try? container.decode(Int.self, forKey: .draftPR) {
                draftPR = String(number)
            } else {
                draftPR = try container.decodeIfPresent(String.self, forKey: .draftPR)
            }
            follows = try container.decodeIfPresent(String.self, forKey: .follows)
            suggestedReviewers = try container.decodeIfPresent([SuggestedReviewer].self, forKey: .suggestedReviewers)
            session = try container.decodeIfPresent(String.self, forKey: .session)
            worktree = try container.decodeIfPresent(String.self, forKey: .worktree)
            branch = try container.decodeIfPresent(String.self, forKey: .branch)
            priority = try container.decodeIfPresent(String.self, forKey: .priority)
            notes = try container.decodeIfPresent(String.self, forKey: .notes)
        }
    }

    private func register(_ args: [String]) async throws -> String {
        let command = "trial register"
        let arguments = try Arguments(
            args, command: command,
            options: ["title", "body", "body-file", "base", "draft-pr", "follows", "session", "worktree", "branch", "priority", "notes",
                      "notes-file", "json"],
            lists: ["suggest"])
        try arguments.noOperands(command: command)
        var input = RegisterInput()
        if let source = arguments.value("json") {
            guard source != "-" || (arguments.value("body-file") != "-" && arguments.value("notes-file") != "-") else {
                throw UsageError("--json - and --body-file - or --notes-file - can't both read stdin")
            }
            do {
                input = try JSONDecoder().decode(RegisterInput.self, from: Data(try read(source).utf8))
            } catch let error as DecodingError {
                throw UsageError("--json isn't a valid registration: \(error)")
            }
        }
        let worktreeArgument = arguments.value("worktree") ?? input.worktree ?? directory
        let checkout = try await Checkout.resolve(worktreeArgument)
        var branch = arguments.value("branch") ?? input.branch
        if branch == nil { branch = try await checkout.currentBranch() }
        var base = arguments.value("base") ?? input.base
        let db = try openDatabase()
        // Registering again without a base keeps the trial on its stack.
        if base == nil, let branch { base = try TrialRecords.record(LocalTrial.id(repoPath: checkout.repoPath, branch: branch), in: db)?.baseRef }
        if base == nil { base = await checkout.defaultBase() }
        let draft = try (arguments.value("draft-pr") ?? input.draftPR).map(Self.draftPR)
        let suggested = try arguments.list("suggest").map { try $0.map(Self.suggestedReviewer) } ?? input.suggestedReviewers
        let priority = try (arguments.value("priority") ?? input.priority).map(Self.priority)
        let sessionId = arguments.value("session") ?? input.session ?? session
        let registration = TrialRegistration(
            repoPath: checkout.repoPath, worktreePath: checkout.worktreePath, branch: branch ?? "", baseRef: base ?? "origin/main",
            title: arguments.value("title") ?? input.title, body: try text("body", in: arguments) ?? input.body,
            sessionId: sessionId, draftPRNumber: draft?.number,
            draftPRRepo: draft?.repo, suggestedReviewers: suggested, priority: priority,
            notes: try text("notes", in: arguments) ?? input.notes, threadId: sessionId == session ? thread : nil)
        let follows = arguments.value("follows") ?? input.follows
        if let follows, PullRequestRef.parse(follows) == nil { throw UsageError("--follows takes owner/name#n, not \(follows)") }
        var trial = try TrialRecords.register(registration, in: db)
        if trial.projectId == nil, let project = try ProjectRecords.find(session: trial.sessionId, pullRequest: follows, in: db) {
            try ProjectRecords.join(project.id, trials: [trial.id], in: db)
            trial = try TrialRecords.record(trial.id, in: db) ?? trial
        }
        return try Self.json(TrialOutput(trial: trial))
    }

    private func updateTrial(_ args: [String]) throws -> String {
        let command = "trial update"
        let arguments = try Arguments(args, command: command, options: ["title", "body", "body-file", "base", "draft-pr", "priority", "notes", "notes-file"])
        let id = try arguments.operand("id", command: command)
        let title = arguments.value("title")
        let body = try text("body", in: arguments)
        let notes = try text("notes", in: arguments)
        let draft = try arguments.value("draft-pr").map(Self.draftPR)
        let priority: TrialPriority?? = try arguments.value("priority").map { $0 == "none" ? nil : try Self.priority($0) }
        let base = arguments.value("base")
        guard title != nil || body != nil || base != nil || draft != nil || priority != nil || notes != nil else {
            throw UsageError("Nothing to update: pass --title, --body-file, --body, --base, --draft-pr, --priority, --notes-file or --notes")
        }
        return try Self.json(TrialRecords.update(
            id, title: title, body: body, baseRef: base, draftPRNumber: draft?.number, draftPRRepo: draft?.repo, priority: priority,
            notes: notes, in: openDatabase()))
    }

    /// Removes the record only; the app sees it go as it would a discard, logging it to History and waking snoozes on it.
    private func deleteTrial(_ args: [String]) throws -> String {
        let command = "trial delete"
        let id = try Arguments(args, command: command).operand("id", command: command)
        let db = try openDatabase()
        guard let trial = try TrialRecords.record(id, in: db) else { throw TrialError.notFound(id) }
        try TrialRecords.delete(id, in: db)
        return try Self.json(trial)
    }

    /// The app publishes, as its button does; this waits for what came of it.
    private func publishTrial(_ args: [String]) async throws -> String {
        let command = "trial publish"
        let arguments = try Arguments(args, command: command, switches: ["as-is"])
        let id = try arguments.operand("id", command: command)
        let db = try openDatabase()
        let request = try await finished(PublishRequests.add(trial: id, asIs: arguments.isSet("as-is"), in: db), in: db)
        switch request.outcome {
        case .published(let url, let warning): return try Self.json(PublishOutput(trial: id, githubURL: url, warning: warning))
        case .failed(let message): throw PublishFailure(message)
        case nil: throw PublishFailure("LGTM is still publishing \(id). Run the command again to keep waiting.")
        }
    }

    /// The request once the app is done with it, or as it stands after `publishTimeout`.
    private func finished(_ request: PublishRequest, in db: Database) async throws -> PublishRequest {
        let clock = ContinuousClock()
        let start = clock.now
        var request = request
        while request.outcome == nil, clock.now - start < publishTimeout {
            if request.startedAt == nil, clock.now - start > pickupTimeout, try PublishRequests.withdraw(request.id, in: db) {
                throw PublishFailure.notTaken
            }
            try await Task.sleep(for: .milliseconds(200))
            guard let current = try PublishRequests.record(request.id, in: db) else { throw PublishFailure.notTaken }
            request = current
        }
        return request
    }

    struct PublishFailure: Error, CustomStringConvertible {
        static let notTaken = PublishFailure(
            "LGTM isn't running, so nothing was published. Open it with `open -ga LGTM` and run the command again.")
        var description: String

        init(_ description: String) {
            self.description = description
        }
    }

    /// The PR a trial became: on GitHub, and as the `url` that opens it in LGTM.
    struct PublishOutput: Encodable {
        var trial: TrialID
        var pullRequest: String?
        var githubURL: URL
        var url: String?
        var warning: String?

        init(trial: TrialID, githubURL: URL, warning: String?) {
            let ref = PullRequestRef.parse(githubURL.absoluteString)
            self.trial = trial
            self.githubURL = githubURL
            self.warning = warning
            pullRequest = ref?.description
            url = ref.map { DeepLink.pullRequest($0).sharedURL().absoluteString }
        }
    }

    private func listTrials(_ args: [String]) throws -> String {
        let command = "trial list"
        let arguments = try Arguments(args, command: command, options: ["session"], switches: ["loose"])
        try arguments.noOperands(command: command)
        var trials = try TrialRecords.list(session: arguments.value("session"), in: openDatabase())
        if arguments.isSet("loose") { trials.removeAll { $0.projectId != nil } }
        return try Self.json(trials)
    }

    // MARK: - Telemetry

    private func waits(_ args: [String]) throws -> String {
        let command = "waits"
        let arguments = try Arguments(args, command: command, options: ["days", "slowest"])
        try arguments.noOperands(command: command)
        let days = try arguments.value("days").map { text in
            guard let days = Double(text), days > 0 else { throw UsageError("--days takes a positive number, not \(text)") }
            return days
        } ?? 7
        let slowest = try arguments.value("slowest").map { text in
            guard let count = Int(text), count >= 0 else { throw UsageError("--slowest takes a count, not \(text)") }
            return count
        } ?? 10
        let db = try openDatabase()
        let since = Date.now.addingTimeInterval(-days * 86_400)
        let summary = WaitSummary(
            waits: try Telemetry.waits(since: since, in: db), requests: try Telemetry.requests(since: since, in: db), since: since,
            slowestCount: slowest)
        return try Self.json(summary)
    }

    // MARK: - Snoozes

    private func snoozeTrial(_ args: [String]) throws -> String {
        let command = "trial snooze"
        let arguments = try Arguments(args, command: command, options: Self.snoozeOptions)
        let id = try arguments.operand("id", command: command)
        let db = try openDatabase()
        guard let trial = try TrialRecords.record(id, in: db) else { throw TrialError.notFound(id) }
        let wake = try snoozeWake(arguments, defaultRepo: trial.draftRepo, waiting: id, in: db)
        let record = SnoozeRecord(wake: wake, note: arguments.value("note"), at: .now)
        try SnoozeRecords.save([id: record], in: db)
        db.notifyChanged()
        return try Self.json(SnoozeOutput(trial: id, record: record))
    }

    private func unsnoozeTrial(_ args: [String]) throws -> String {
        let command = "trial unsnooze"
        let id = try Arguments(args, command: command).operand("id", command: command)
        let db = try openDatabase()
        guard try SnoozeRecords.record(id, in: db) != nil || TrialRecords.record(id, in: db) != nil else { throw TrialError.notFound(id) }
        try SnoozeRecords.save([id: nil], in: db)
        db.notifyChanged()
        return try Self.json(SnoozeOutput(trial: id, record: nil))
    }

    private func snoozePR(_ args: [String]) async throws -> String {
        let command = "pr snooze"
        let arguments = try Arguments(args, command: command, options: Self.snoozeOptions)
        let repo = await currentRepo()
        let pullRequest = try pullRequestOperand(arguments, command: command, defaultRepo: repo)
        let db = try openDatabase()
        let wake = try snoozeWake(arguments, defaultRepo: pullRequest.repo, waiting: pullRequest.key, in: db)
        let record = SnoozeRecord(wake: wake, note: arguments.value("note"), at: .now)
        try SnoozeRecords.save([pullRequest.key: record], in: db)
        db.notifyChanged()
        return try Self.json(SnoozeOutput(pullRequest: pullRequest, record: record))
    }

    private func unsnoozePR(_ args: [String]) async throws -> String {
        let command = "pr unsnooze"
        let arguments = try Arguments(args, command: command)
        let pullRequest = try pullRequestOperand(arguments, command: command, defaultRepo: await currentRepo())
        let db = try openDatabase()
        try SnoozeRecords.save([pullRequest.key: nil], in: db)
        db.notifyChanged()
        return try Self.json(SnoozeOutput(pullRequest: pullRequest, record: nil))
    }

    private static let snoozeOptions: Set<String> = ["note", "until-pr", "until-trial", "until"]

    private func pullRequestOperand(_ arguments: Arguments, command: String, defaultRepo: String?) throws -> PullRequestRef {
        let text = try arguments.operand("pr", command: command)
        guard let ref = PullRequestRef.parse(text, defaultRepo: defaultRepo) else {
            throw UsageError("<pr> takes owner/repo#n, a PR link, or repo#n or #n inside a checkout, not \(text)")
        }
        return ref
    }

    /// The GitHub repo of the checkout the command runs in, for `#n` and `repo#n`.
    private func currentRepo() async -> String? {
        guard let url = try? await Shell.run(["git", "remote", "get-url", "origin"], in: directory) else { return nil }
        return GitHubRemote.repo(fromURL: url.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The wake the options ask for. `--until-pr` takes several PRs, repeated or comma-separated, and waits on all of them.
    /// `key` is the snoozed item's, so it can't wait on itself.
    private func snoozeWake(_ arguments: Arguments, defaultRepo: String?, waiting key: String, in db: Database) throws -> SnoozeWake {
        let wakes = ["until-pr", "until-trial", "until"].filter { arguments.value($0) != nil }
        guard wakes.count == 1 else { throw UsageError("Pass one of --until-pr, --until-trial or --until") }
        if let texts = arguments.list("until-pr") {
            let text = texts.joined(separator: ",")
            guard let blockers = PullRequestRef.parseList(text, defaultRepo: defaultRepo) else {
                throw UsageError("--until-pr takes owner/repo#n, repo#n or PR links, not \(text)")
            }
            guard !blockers.contains(where: { $0.key == key }) else { throw UsageError("A PR can't wait on itself") }
            return .merged(blockers)
        }
        if let blockerId = arguments.value("until-trial") {
            guard blockerId != key else { throw UsageError("A trial can't wait on itself") }
            guard let blocker = try TrialRecords.record(blockerId, in: db) else { throw TrialError.notFound(blockerId) }
            // A trial that mirrors a GitHub draft already has its PR.
            if let number = blocker.draftPRNumber, let repo = blocker.draftRepo {
                return .merged([PullRequestRef(repo: repo, number: number)])
            }
            return .trialMerged(blockerId)
        }
        let text = arguments.value("until") ?? ""
        guard let date = Self.date(text) else { throw UsageError("--until takes an ISO 8601 date and time, not \(text)") }
        guard date > .now else { throw UsageError("--until \(text) is in the past") }
        return .until(date)
    }

    /// "2026-12-15T09:00:00-05:00", or without an offset in the local time zone.
    static func date(_ text: String) -> Date? {
        if let date = try? Date(text, strategy: .iso8601) { return date }
        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm"] {
            local.dateFormat = format
            if let date = local.date(from: text) { return date }
        }
        return nil
    }

    /// A trial's or PR's snooze as `lgtm` prints it; `snoozed` is false after unsnooze.
    struct SnoozeOutput: Encodable {
        var trial: TrialID?
        var pullRequest: String?
        var snoozed: Bool
        var note: String?
        var until: Date?
        var untilPRs: [String]?
        var untilTrial: TrialID?

        init(trial: TrialID? = nil, pullRequest: PullRequestRef? = nil, record: SnoozeRecord?) {
            self.trial = trial
            self.pullRequest = pullRequest?.description
            snoozed = record != nil
            note = record?.note
            until = record?.until
            untilPRs = record.flatMap { $0.blockers.isEmpty ? nil : $0.blockers.map(\.description) }
            untilTrial = record?.blockerTrial
        }
    }

    // MARK: - Projects

    private func findProject(_ args: [String]) throws -> String {
        let command = "project find"
        let arguments = try Arguments(args, command: command, options: ["session", "pr"])
        try arguments.noOperands(command: command)
        let pullRequest = arguments.value("pr")
        if let pullRequest, PullRequestRef.parse(pullRequest) == nil { throw UsageError("--pr takes owner/name#n, not \(pullRequest)") }
        let db = try openDatabase()
        let project = try ProjectRecords.find(session: arguments.value("session") ?? session, pullRequest: pullRequest, in: db)
        return try project.map { try Self.json(ProjectOutput(project: $0, db: db)) } ?? "null"
    }

    private func createProject(_ args: [String]) throws -> String {
        let command = "project create"
        let arguments = try Arguments(args, command: command, options: ["name", "id"])
        try arguments.noOperands(command: command)
        guard let name = arguments.value("name"), !name.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw UsageError("`lgtm project create` needs --name")
        }
        let db = try openDatabase()
        return try Self.json(ProjectOutput(project: ProjectRecords.create(name: name, id: arguments.value("id"), in: db), db: db))
    }

    private func joinProject(_ args: [String]) throws -> String {
        let command = "project join"
        let arguments = try Arguments(args, command: command, lists: ["session", "trial", "pr"])
        let id = try arguments.operand("id", command: command)
        let db = try openDatabase()
        let project = try ProjectRecords.join(
            id, sessions: arguments.list("session") ?? session.map { [$0] } ?? [], trials: arguments.list("trial") ?? [],
            pullRequests: arguments.list("pr") ?? [], in: db)
        return try Self.json(ProjectOutput(project: project, db: db))
    }

    private func leaveProject(_ args: [String]) throws -> String {
        let command = "project leave"
        let arguments = try Arguments(args, command: command, lists: ["session", "trial", "pr"])
        let id = try arguments.operand("id", command: command)
        let trials = arguments.list("trial") ?? []
        let pullRequests = arguments.list("pr") ?? []
        // The current session leaves only when nothing else was named, so taking out a trial never drops the session.
        let sessions = arguments.list("session") ?? (trials.isEmpty && pullRequests.isEmpty ? session.map { [$0] } ?? [] : [])
        guard !sessions.isEmpty || !trials.isEmpty || !pullRequests.isEmpty else {
            throw UsageError("`lgtm project leave` needs --session, --trial or --pr")
        }
        let db = try openDatabase()
        let project = try ProjectRecords.leave(id, sessions: sessions, trials: trials, pullRequests: pullRequests, in: db)
        return try Self.json(ProjectOutput(project: project, db: db))
    }

    private func projectNotes(_ args: [String]) throws -> String {
        let command = "project notes"
        let id = try Arguments(args, command: command).operand("id", command: command)
        let db = try openDatabase()
        guard try ProjectRecords.record(id, in: db) != nil else { throw ProjectError.notFound(id) }
        return ProjectRecords.notesURL(id, in: db).path
    }

    /// A project as `lgtm` prints it: its record plus where its notes are and the link that opens it in LGTM.
    struct ProjectOutput: Encodable {
        var project: Project
        var notesPath: String

        init(project: Project, db: Database) {
            self.project = project
            notesPath = ProjectRecords.notesURL(project.id, in: db).path
        }

        private enum CodingKeys: String, CodingKey {
            case notesPath, url
        }

        func encode(to encoder: Encoder) throws {
            try project.encode(to: encoder)
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(notesPath, forKey: .notesPath)
            try container.encode(DeepLink.project(project.id).sharedURL().absoluteString, forKey: .url)
        }
    }

    /// A registered trial plus the link that opens it in LGTM.
    struct TrialOutput: Encodable {
        var trial: LocalTrial

        private enum CodingKeys: String, CodingKey {
            case url
        }

        func encode(to encoder: Encoder) throws {
            try trial.encode(to: encoder)
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(DeepLink.trial(trial.id).sharedURL().absoluteString, forKey: .url)
        }
    }

    // MARK: - Groups

    private func listGroups(_ args: [String]) throws -> String {
        let command = "group list"
        try Arguments(args, command: command).noOperands(command: command)
        return try Self.json(ReviewGroups.all(in: openDatabase()))
    }

    private func createGroup(_ args: [String]) throws -> String {
        let command = "group create"
        let arguments = try Arguments(args, command: command, options: ["name", "project"], lists: ["trial", "pr"])
        try arguments.noOperands(command: command)
        guard let name = arguments.value("name")?.trimmingCharacters(in: .whitespaces), !name.isEmpty else {
            throw UsageError("`lgtm group create` needs --name")
        }
        return try Self.json(ReviewGroups.form(
            name: name, trials: arguments.list("trial") ?? [], pullRequests: arguments.list("pr") ?? [],
            movingTo: arguments.value("project"), in: openDatabase()))
    }

    private func addToGroup(_ args: [String]) throws -> String {
        let command = "group add"
        let arguments = try Arguments(args, command: command, lists: ["trial", "pr"])
        let id = try arguments.operand("id", command: command)
        let trials = arguments.list("trial") ?? []
        let pullRequests = arguments.list("pr") ?? []
        guard !trials.isEmpty || !pullRequests.isEmpty else { throw UsageError("`lgtm group add` needs --trial or --pr") }
        return try Self.json(ReviewGroups.extend(id, trials: trials, pullRequests: pullRequests, in: openDatabase()))
    }

    private func deleteGroup(_ args: [String]) throws -> String {
        let command = "group delete"
        let id = try Arguments(args, command: command).operand("id", command: command)
        let db = try openDatabase()
        let group = try ReviewGroups.find(id, in: db)
        try ReviewGroups.delete(group.id, in: db)
        db.notifyChanged()
        return try Self.json(group)
    }

    // MARK: - Replies

    private func reply(_ args: [String]) throws -> String {
        let command = "reply"
        let arguments = try Arguments(args, command: command, options: ["comment", "body", "body-file"], lists: ["commit"], switches: ["overall"])
        let key = try arguments.operand("review-key", command: command)
        let comment = arguments.value("comment")
        guard (comment == nil) == arguments.isSet("overall") else { throw UsageError("Pass either --comment <id> or --overall") }
        guard let body = try text("body", in: arguments) else { throw UsageError("Pass the answer with --body-file <path|-> or --body <text>") }
        let reply = try ReplyRecords.add(to: key, comment: comment, body: body, commits: arguments.list("commit") ?? [], in: openDatabase())
        return try Self.json(ReplyOutput(reply))
    }

    struct ReplyOutput: Encodable {
        var id: Int64
        var review: String
        var comment: String?
        var body: String
        var commits: [String]

        init(_ reply: ClaudeReply) {
            id = reply.id
            review = reply.reviewKey
            comment = reply.comment
            body = reply.body
            commits = reply.commits
        }
    }

    // MARK: - Helpers

    /// `--<option> <text>`, or `--<option>-file <path|->`.
    private func text(_ option: String, in arguments: Arguments) throws -> String? {
        if let text = arguments.value(option) {
            guard arguments.value("\(option)-file") == nil else { throw UsageError("Pass --\(option) or --\(option)-file, not both") }
            return text
        }
        return try arguments.value("\(option)-file").map(read)
    }

    private func read(_ source: String) throws -> String {
        if source == "-" { return input.read() }
        let url = URL(fileURLWithPath: source, relativeTo: URL(fileURLWithPath: directory, isDirectory: true))
        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw UsageError("Can't read \(source): \(error.localizedDescription)")
        }
    }

    /// "12" or "owner/name#12".
    static func draftPR(_ text: String) throws -> (number: Int, repo: String?) {
        if let number = Int(text), number > 0 { return (number, nil) }
        guard let ref = PullRequestRef.parse(text) else {
            throw UsageError("--draft-pr takes a PR number or owner/name#n, not \(text)")
        }
        return (ref.number, ref.repo)
    }

    static func priority(_ text: String) throws -> TrialPriority {
        guard let priority = TrialPriority(rawValue: text.lowercased()) else {
            throw UsageError("--priority takes \(TrialPriority.allCases.map(\.rawValue).joined(separator: ", ")), not \(text)")
        }
        return priority
    }

    /// "login: why", or a bare login.
    static func suggestedReviewer(_ text: String) throws -> SuggestedReviewer {
        let parts = text.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let login = parts.first, !login.isEmpty, !login.contains(" ") else {
            throw UsageError("--suggest takes \"login: reason\", not \(text)")
        }
        let reason = parts.count > 1 && !parts[1].isEmpty ? parts[1] : nil
        return SuggestedReviewer(login: login, reason: reason)
    }

    static func json<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try StateCoding.encoder().encode(value), as: UTF8.self)
    }
}

/// The checkout a trial is registered from, found with git like the skill used to.
struct Checkout {
    var worktreePath: String
    /// The main checkout, the parent of the git common dir.
    var repoPath: String

    static func resolve(_ path: String) async throws -> Checkout {
        let worktree = try await git(["rev-parse", "--show-toplevel"], in: path)
        let common = try await git(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: worktree)
        // git prints a canonical path; URL and standardizingPath would turn /private/var into /var.
        let repo = (common as NSString).deletingLastPathComponent
        return Checkout(worktreePath: worktree, repoPath: repo)
    }

    func currentBranch() async throws -> String {
        let branch = try await Self.git(["rev-parse", "--abbrev-ref", "HEAD"], in: worktreePath)
        guard branch != "HEAD" else { throw UsageError("\(worktreePath) is on a detached HEAD; check out the trial's branch or pass --branch") }
        return branch
    }

    /// origin's default branch, e.g. "origin/main", or "origin/main" when origin/HEAD isn't set.
    func defaultBase() async -> String {
        (try? await Self.git(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"], in: worktreePath)) ?? "origin/main"
    }

    private static func git(_ args: [String], in directory: String) async throws -> String {
        do {
            return try await Shell.run(["git"] + args, in: directory).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch let failure as Shell.Failure {
            throw UsageError("\(directory) isn't a usable git checkout: \(failure.message)")
        }
    }
}
