import AppKit
import SwiftUI
import WebKit

/// `inbox`, `snapshot:inbox` and `inbox-shelf`. Read and done only print their `gh` commands.
@MainActor
enum InboxDebug {
    static func run(_ command: String, app: DebugApp) async -> Bool {
        switch command {
        case "inbox": await printInbox(app)
        case "snapshot:inbox": await snapshot(app)
        case "snapshot:inbox-actions": await snapshotActionsOnly(app)
        case "inbox-shelf": await dumpShelf(app)
        default: return false
        }
        return true
    }

    /// The mapped inbox, a second poll, then the `gh` commands read and done would run.
    private static func printInbox(_ app: DebugApp) async {
        let inbox = app.inbox
        let store = app.store
        inbox.dryRun = true
        let start = Date.now
        await inbox.refresh()
        if let error = inbox.lastError { return print("error: \(error)") }
        print("\(store.inbox.count) listed, \(store.unreadInbox.count) unread, in \(DebugSnapshot.seconds(since: start))")
        for item in store.inbox {
            let details = item.details.map { "\($0.state.label)\($0.ci.map { ", \($0.label)" } ?? "")\($0.author.map { ", by \($0)" } ?? "")" } ?? "-"
            print("  [\(item.id)] \(item.reasonLabel) · \(item.location) · \(item.kind) · \(details)\n    \(item.title)\n    \(item.url)")
        }
        let reasons = Dictionary(grouping: store.inbox, by: \.reasonLabel).mapValues(\.count)
        print("by reason: \(reasons.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))")
        let ci = Dictionary(grouping: store.inbox.compactMap(\.visibleCI), by: \.label).mapValues(\.count)
        print("CI: \(ci.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))")
        let before = Date.now
        await inbox.refresh()
        print("second poll: \(inbox.lastPollChanged ? "changed" : "not modified (304)"), \(store.inbox.count) items in \(DebugSnapshot.seconds(since: before))")
        guard let first = store.inbox.first else { return }
        await inbox.markRead([first]).value
        print("after mark read: \(first.id) unread=\(inbox.item(first.id)?.unread.description ?? "gone")")
        await inbox.markDone([first]).value
        print("after mark done: \(first.id) \(inbox.item(first.id) == nil ? "removed" : "still listed"), \(store.inbox.count) left")
        await inbox.markAllDone().value
        print("after mark all done: \(store.inbox.count) left")
    }

    /// The sidebar and popover, a PR, an issue and another thread in native mode, then a thread's GitHub page dropped
    /// as if done on github.com.
    private static func snapshot(_ app: DebugApp) async {
        let store = app.store
        let inbox = app.inbox
        inbox.dryRun = true
        ConversationModel.dryRun = true
        ReviewersModel.dryRun = true
        MergeModel.dryRun = true
        let defaults = UserDefaults.standard
        let savedMode = defaults.object(forKey: Preferences.inboxViewModeKey)
        defer { defaults.set(savedMode, forKey: Preferences.inboxViewModeKey) }
        do {
            await app.loadProjectState()
            print(
                "\(store.inbox.count) in the inbox, \(store.inboxList.count) listed (the rest on their PR's row), " +
                "\(store.unreadInbox.count) unread, \(store.remotePRs.count) PRs")
            app.hub.selectedItems = []
            if store.unreadInbox.count < 2 {
                inbox.simulate(unread: Set(store.inbox.enumerated().filter { $0.offset % 3 == 0 }.map(\.element.id)), done: [])
            }
            let mainWindow = app.mainWindow(MainWindowState())
            compare(try await render(mainWindow, hovered: false), try await render(mainWindow, hovered: true), name: "sidebar")
            let menu = app.menu()
            let menuSize = NSSize(width: 380, height: 700)
            compare(
                try await render(menu, size: menuSize, hovered: false), try await render(menu, size: menuSize, hovered: true),
                name: "popover")

            let state = MainWindowState()
            let window = DebugSnapshot.window(app.mainWindow(state))
            try await Task.sleep(for: .seconds(1.5))
            try await DebugSnapshot.capture(window, name: "inbox", webView: state.page.webView)
            defaults.set(InboxViewMode.native.rawValue, forKey: Preferences.inboxViewModeKey)
            await simulateMissingKinds(app)
            try await snapshotNative(app, state: state, window: window)
            try await snapshotActions(app)
            defaults.set(InboxViewMode.web.rawValue, forKey: Preferences.inboxViewModeKey)
            let real = store.inboxList.filter { !$0.id.hasPrefix("debug-") }
            guard real.count >= 2 else { return print("fewer than two threads, none to open") }
            let opened = real[1]
            app.hub.openInbox(opened.id)
            print("opening \(inbox.pageURL(for: opened))")
            try await Task.sleep(for: .seconds(1))
            try await DebugSnapshot.wait(seconds: 20) { !state.inboxBrowser.isLoading }
            try await Task.sleep(for: .seconds(2))
            print("pane shows \(state.inboxBrowser.currentURL?.absoluteString ?? "nothing")")
            try await DebugSnapshot.capture(window, name: "inbox-pane", webView: state.inboxBrowser.webView)
            inbox.simulate(unread: [], done: [opened.id])
            try await Task.sleep(for: .seconds(1))
            print("after done on GitHub: \(inbox.item(opened.id).map { "kept, doneOnGitHub=\($0.doneOnGitHub)" } ?? "removed")")
            try await DebugSnapshot.capture(window, name: "inbox-gone", webView: state.inboxBrowser.webView)
        } catch {
            print("error: \(error)")
        }
    }

    /// An issue the user took part in and a workflow run, listed as threads when the inbox has none; nothing is sent.
    private static func simulateMissingKinds(_ app: DebugApp) async {
        let inbox = app.store.inboxList
        var added: [InboxItem] = []
        if !inbox.contains(where: { $0.kind == .issue }),
           let output = try? await Shell.run([
               "gh", "api", "search/issues?q=is:issue+involves:@me+comments:>2&sort=updated&per_page=1",
               "--jq", ".items[0] | [.repository_url, .number, .title, .html_url] | @tsv"]),
           case let fields = output.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\t"),
           fields.count == 4, let number = Int(fields[1]), let url = URL(string: fields[3]) {
            let repo = fields[0].replacingOccurrences(of: "https://api.github.com/repos/", with: "")
            added.append(InboxItem(
                id: "debug-issue", reason: "mention", kind: .issue, title: fields[2], repo: repo, number: number, url: url,
                updatedAt: .now.addingTimeInterval(-3600), unread: true))
        }
        if !inbox.contains(where: { InboxSubject($0) == .summary }), let repo = inbox.first?.repo {
            added.append(InboxItem(
                id: "debug-run", reason: "ci_activity", kind: .checkSuite, title: "CI workflow run failed for main branch",
                repo: repo, number: nil, url: URL(string: "https://github.com/\(repo)/actions")!,
                updatedAt: .now.addingTimeInterval(-7200), unread: true))
        }
        guard !added.isEmpty else { return }
        print("simulated threads: \(added.map { "\($0.kind) \($0.location)" }.joined(separator: ", "))")
        app.inbox.simulate(adding: added)
    }

    /// The first PR, issue and thread of another kind, each opened in native mode; the browser must stay unused.
    private static func snapshotNative(_ app: DebugApp, state: MainWindowState, window: NSWindow) async throws {
        let inbox = app.store.inboxList
        let picks: [(String, InboxItem?)] = [
            ("pr", inbox.first { $0.kind == .pullRequest }), ("issue", inbox.first { $0.kind == .issue }),
            ("summary", inbox.first { InboxSubject($0) == .summary }),
        ]
        for (name, item) in picks {
            guard let item else {
                print("native \(name): no such thread in the inbox")
                continue
            }
            let subject = InboxSubject(item)
            app.hub.openInbox(item.id)
            try await Task.sleep(for: .milliseconds(500))
            try await DebugSnapshot.wait(seconds: 30) {
                subject == .summary || state.inboxThreads.conversation(for: subject) != nil || state.inboxThreads.error(for: subject) != nil
            }
            try await Task.sleep(for: .seconds(2))
            let loaded = state.inboxThreads.conversation(for: subject)
                .map { "\($0.items.count) timeline items, \($0.state)\($0.isIssue ? " issue" : "")" }
                ?? state.inboxThreads.error(for: subject).map { "error: \($0)" } ?? "summary card"
            print("native \(name): \(item.location) “\(item.title)” (\(item.kind)), \(loaded)")
            try await DebugSnapshot.capture(window, name: "inbox-native-\(name)", webView: subject == .summary ? nil : state.webView(for: subject))
            if let target = subject.reviewTarget { try await snapshotChanges(app.hub.model(for: target), state: state, window: window) }
        }
        print("browser after native mode: \(state.inboxBrowser.currentURL?.absoluteString ?? "never loaded")")
    }

    /// An inbox PR opens as a review, so it has a Changes view too.
    private static func snapshotChanges(_ model: ReviewModel, state: MainWindowState, window: NSWindow) async throws {
        state.show(.changes, for: model)
        try await DebugSnapshot.wait(seconds: 60) { model.diff != nil || model.errorMessage != nil }
        try await Task.sleep(for: .seconds(2))
        print("native pr changes: \(model.files.count) files, destination \(model.destination), \(model.errorMessage ?? "no error")")
        try await DebugSnapshot.capture(window, name: "inbox-native-pr-changes", webView: state.page.webView)
        state.show(.conversation, for: model)
    }

    // MARK: - Acting on a conversation

    /// Only the actions part of `snapshot:inbox`, for iterating on it.
    private static func snapshotActionsOnly(_ app: DebugApp) async {
        app.inbox.dryRun = true
        ConversationModel.dryRun = true
        ReviewersModel.dryRun = true
        MergeModel.dryRun = true
        let defaults = UserDefaults.standard
        let savedMode = defaults.object(forKey: Preferences.inboxViewModeKey)
        defer { defaults.set(savedMode, forKey: Preferences.inboxViewModeKey) }
        defaults.set(InboxViewMode.native.rawValue, forKey: Preferences.inboxViewModeKey)
        await app.inbox.refresh()
        do {
            try await snapshotActions(app)
        } catch {
            print("error: \(error)")
        }
    }

    /// A PR's threads, reactions, status box and composer, then an issue's close menu, each in a fresh window.
    /// Every mutation only prints its command.
    /// Threads come from the Inbox list: one on a listed PR opens that PR's review instead of the Inbox page.
    private static func snapshotActions(_ app: DebugApp) async throws {
        let inbox = app.store.inboxList
        guard let pr = await prWithThreads(inbox) ?? inbox.first(where: { $0.kind == .pullRequest }) else {
            return print("actions: no PR in the inbox")
        }
        let subject = InboxSubject(pr)
        app.hub.openInbox(pr.id)
        var state = MainWindowState()
        state.openThread(pr.id)
        var window = DebugSnapshot.window(app.mainWindow(state))
        try await Task.sleep(for: .milliseconds(500))
        try await DebugSnapshot.wait(seconds: 30) { state.inboxThreads.conversation(for: subject) != nil }
        guard let model = state.inboxThreads.model(for: subject), var conversation = model.conversation else {
            return print("actions: \(pr.location) didn't load")
        }
        if !conversation.items.contains(where: { !$0.threads.isEmpty }) {
            conversation.items.insert(simulatedThreads(conversation), at: 0)
            model.simulate(conversation)
            print("actions: \(pr.location) has no review threads, showing made-up ones")
        }
        let can = conversation.can
        print("actions: \(pr.location) “\(conversation.title)”, viewer can \(can), authored \(conversation.viewerDidAuthor)")
        let threads = conversation.items.flatMap(\.threads)
        print("  threads: \(threads.map { "\($0.path) resolved=\($0.isResolved) can=\($0.can)" })")
        if let open = threads.filter({ !$0.isResolved && $0.can.resolve }).dropFirst().first {
            _ = await model.perform([.resolve(threadId: open.threadId)])
        }
        if can.react { _ = await model.perform([.react(subjectId: conversation.id, content: "THUMBS_UP")]) }
        if let comment = conversation.items.first(where: { ($0.kind == .comment || $0.kind == .review) && $0.can.react }) {
            _ = await model.perform([.react(subjectId: comment.id, content: "HEART"), .react(subjectId: comment.id, content: "ROCKET")])
        }
        try await Task.sleep(for: .seconds(1))
        let replyTo = threads.first { !$0.isResolved && $0.can.reply }?.id ?? ""
        try await run(Self.openReply, on: state.page, ["part": replyTo, "text": "Good catch — renamed it in the next commit."])
        try await DebugSnapshot.capture(window, name: "inbox-actions-threads", webView: state.page.webView)
        try await run(Self.typeComment, on: state.page, ["text": "Thanks! One more thought on the **retry policy** below.", "mode": "comment"])
        try await DebugSnapshot.capture(window, name: "inbox-actions-composer", webView: state.page.webView)
        if let reviewable = await reviewablePR(inbox) {
            window.orderOut(nil)
            app.hub.openInbox(reviewable.id)
            state = MainWindowState()
            state.openThread(reviewable.id)
            window = DebugSnapshot.window(app.mainWindow(state))
            try await DebugSnapshot.wait(seconds: 30) { state.inboxThreads.conversation(for: InboxSubject(reviewable)) != nil }
            try await Task.sleep(for: .seconds(1.5))
            print("actions: reviewing \(reviewable.location)")
            try await run(Self.typeComment, on: state.page, ["text": "Ship it once CI is green.", "mode": "review"])
            try await DebugSnapshot.capture(window, name: "inbox-actions-review", webView: state.page.webView)
        }
        guard let issue = await openIssue(app) ?? inbox.first(where: { $0.kind == .issue }) else {
            return print("actions: no issue in the inbox")
        }
        window.orderOut(nil)
        app.hub.openInbox(issue.id)
        state = MainWindowState()
        state.openThread(issue.id)
        window = DebugSnapshot.window(app.mainWindow(state))
        try await Task.sleep(for: .milliseconds(500))
        try await DebugSnapshot.wait(seconds: 30) { state.inboxThreads.conversation(for: InboxSubject(issue)) != nil }
        try await Task.sleep(for: .seconds(1.5))
        let issueCan = state.inboxThreads.conversation(for: InboxSubject(issue))?.can
        print("actions: issue \(issue.location), viewer can \(issueCan.map { "\($0)" } ?? "-")")
        try await run(Self.openCloseMenu, on: state.inboxPage, [:])
        try await DebugSnapshot.capture(window, name: "inbox-actions-issue", webView: state.inboxPage.webView)
        window.orderOut(nil)
    }

    /// An open issue the user takes part in, listed as a thread so its close menu has something to close; read-only.
    private static func openIssue(_ app: DebugApp) async -> InboxItem? {
        guard let output = try? await Shell.run([
                "gh", "api", "search/issues?q=is:issue+is:open+involves:@me&sort=updated&per_page=1",
                "--jq", ".items[0] | [.repository_url, .number, .title, .html_url] | @tsv"]),
              case let fields = output.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\t"),
              fields.count == 4, let number = Int(fields[1]), let url = URL(string: fields[3])
        else { return nil }
        let repo = fields[0].replacingOccurrences(of: "https://api.github.com/repos/", with: "")
        let item = InboxItem(
            id: "debug-open-issue", reason: "author", kind: .issue, title: fields[2], repo: repo, number: number, url: url,
            updatedAt: .now, unread: false)
        app.inbox.simulate(adding: [item])
        return item
    }

    /// An open inbox PR someone else wrote, which the viewer can review; read-only fetches.
    private static func reviewablePR(_ inbox: [InboxItem]) async -> InboxItem? {
        for item in inbox.filter({ $0.kind == .pullRequest && $0.details?.state == .open }).prefix(8) {
            guard let ref = InboxSubject(item).ref, let conversation = try? await ConversationClient.fetch(ref) else { continue }
            if conversation.can.review { return item }
        }
        return nil
    }

    /// The first inbox PR, of the first eight, whose conversation has review threads; read-only fetches.
    private static func prWithThreads(_ inbox: [InboxItem]) async -> InboxItem? {
        for item in inbox.filter({ $0.kind == .pullRequest }).prefix(8) {
            guard let ref = InboxSubject(item).ref, let conversation = try? await ConversationClient.fetch(ref) else { continue }
            let threads = conversation.items.flatMap(\.threads)
            if threads.count >= 2 && threads.contains(where: { $0.can.reply }) { return item }
        }
        return nil
    }

    private static func simulatedThreads(_ conversation: PRConversation) -> TimelineItem {
        let reviewer = GitHubActor(login: "octocat", isBot: false, avatarURL: "https://github.com/octocat.png?size=48")
        let can = ThreadAbilities(reply: true, resolve: true, unresolve: false)
        let first = ConversationComment(
            id: "debug-c1", author: reviewer, body: "Should this retry forever? A cap would keep a dead endpoint from spinning.",
            at: .now.addingTimeInterval(-1800), can: CommentAbilities(react: true))
        let second = ConversationComment(
            id: "debug-c2", author: reviewer, body: "Nit: `delay` reads better as `backoff`.", at: .now.addingTimeInterval(-1700),
            can: CommentAbilities(react: true))
        let threads = [
            ConversationThread(
                id: "debug-t1-r", threadId: "debug-t1", can: can, path: "Sources/Retry.swift", line: 42, isResolved: false,
                isOutdated: false, hunk: [" func retry() {", "-    delay *= 2", "+    delay = min(delay * 2, maxDelay)"], comments: [first]),
            ConversationThread(
                id: "debug-t2-r", threadId: "debug-t2", can: can, path: "Sources/Retry.swift", line: 51, isResolved: false,
                isOutdated: false, hunk: [], comments: [second]),
        ]
        return TimelineItem(
            id: "debug-review", kind: .review, at: .now.addingTimeInterval(-1800), actor: reviewer, body: "",
            verdict: "COMMENTED", threads: threads)
    }

    private static func run(_ script: String, on page: DiffPage, _ arguments: [String: Any]) async throws {
        _ = try await page.webView.callAsyncJavaScript(script, arguments: arguments, contentWorld: .page)
        try await Task.sleep(for: .milliseconds(400))
    }

    private static let openReply = """
        if (part) discussion.replies[part] = text;
        renderTimeline();
        const box = part && document.getElementById("rp-" + part);
        const thread = box ? box.closest(".tl-card") : document.querySelector(".thread");
        if (thread) document.getElementById("main").scrollTop += thread.getBoundingClientRect().top - 60;
        """

    private static let typeComment = """
        discussion.composer = text;
        discussion.mode = mode;
        discussion.verdict = mode === "review" ? "APPROVE" : "COMMENT";
        renderTimeline();
        const box = document.querySelector(".tl-actions");
        if (box) document.getElementById("main").scrollTop += box.getBoundingClientRect().top - 24;
        """

    private static let openCloseMenu = """
        discussion.menu = "close";
        renderTimeline();
        const box = document.querySelector(".tl-actions");
        if (box) document.getElementById("main").scrollTop += box.getBoundingClientRect().top - 24;
        """

    /// Hover state is read when a row is built, so each state gets its own window.
    private static func render(
        _ root: some View, size: NSSize = NSSize(width: 1500, height: 920), hovered: Bool
    ) async throws -> NSBitmapImageRep {
        DebugUI.forcesHover = hovered
        defer { DebugUI.forcesHover = false }
        let window = DebugSnapshot.window(root, size: size)
        window.appearance = NSAppearance(named: .aqua)
        try await Task.sleep(for: .seconds(1.5))
        guard let bitmap = try await DebugSnapshot.bitmap(of: window, webView: nil) else { throw DebugError.failed("no bitmap") }
        window.orderOut(nil)
        return bitmap
    }

    /// Writes both renders and prints where they differ by more than the hover tint, in points.
    private static func compare(_ plain: NSBitmapImageRep, _ hovered: NSBitmapImageRep, name: String) {
        try? DebugSnapshot.write(plain, to: DebugSnapshot.path("\(name)-plain"))
        try? DebugSnapshot.write(hovered, to: DebugSnapshot.path("\(name)-hovered"))
        guard plain.pixelsWide == hovered.pixelsWide, plain.pixelsHigh == hovered.pixelsHigh,
              let a = plain.bitmapData, let b = hovered.bitmapData, plain.bytesPerRow == hovered.bytesPerRow
        else { return print("\(name): renders differ in size") }
        let samples = plain.samplesPerPixel
        let scale = Double(plain.pixelsWide) / plain.size.width
        var changed = 0
        var columns: [Int: Int] = [:]
        var minX = Int.max, maxX = -1, minY = Int.max, maxY = -1
        for y in 0..<plain.pixelsHigh {
            for x in 0..<plain.pixelsWide {
                let offset = y * plain.bytesPerRow + x * samples
                let differs = (0..<min(samples, 3)).contains { abs(Int(a[offset + $0]) - Int(b[offset + $0])) > 64 }
                guard differs else { continue }
                changed += 1
                columns[Int(Double(x) / scale) / 10 * 10, default: 0] += 1
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard changed > 0 else { return print("\(name): identical") }
        let box = [minX, minY, maxX, maxY].map { Int(Double($0) / scale) }
        print("\(name): \(changed) px changed, within x \(box[0])...\(box[2]) y \(box[1])...\(box[3]) of \(Int(plain.size.width))pt")
        print("  by 10pt column: \(columns.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: " "))")
    }

    /// Loads an already-read PR thread with its notification bar, prints the bar's forms, then presses Done with every
    /// request to GitHub blocked. Run it from a copy of LGTM.app so the web view is signed in.
    private static func dumpShelf(_ app: DebugApp) async {
        let inbox = app.inbox
        inbox.dryRun = true
        await inbox.refresh()
        guard let item = app.store.inbox.first(where: { !$0.unread && $0.kind == .pullRequest }) else { return print("no read PR thread") }
        let browser = GitHubBrowser()
        let window = DebugSnapshot.window(Color.clear)
        window.contentView = browser.webView
        browser.show(inbox.pageURL(for: item), threadId: item.id)
        print("loading \(inbox.pageURL(for: item))")
        try? await Task.sleep(for: .seconds(1))
        try? await DebugSnapshot.wait(seconds: 20) { !browser.isLoading }
        try? await Task.sleep(for: .seconds(3))
        let dump = try? await browser.webView.callAsyncJavaScript(shelfForms, contentWorld: .page)
        print(dump as? String ?? "nothing")
        var caught: [InboxItem.ID] = []
        browser.onDone = { id in
            caught.append(id)
            inbox.doneOnPage(id)
        }
        let clicked = try? await browser.webView.callAsyncJavaScript(pressDone, contentWorld: .page)
        try? await Task.sleep(for: .seconds(1))
        let leak = try? await browser.webView.callAsyncJavaScript("return window.lgtmDebugLeak || 'none'", contentWorld: .page)
        print("clicked: \(clicked as? String ?? "-"), caught: \(caught), expected \(item.id), leaked to GitHub: \(leak as? String ?? "-")")
        print("after Done on the page: \(inbox.item(item.id) == nil ? "removed" : "still listed")")
    }

    private static let shelfForms = """
        const forms = [...document.querySelectorAll('form')].filter((f) => /notification/.test(f.getAttribute('action') || ''));
        const shelf = [...document.querySelectorAll('[class*="notification-shelf"], notification-shelf-watcher')];
        return forms.map((f) => f.outerHTML).join('\\n----\\n') + '\\n==== shelf ====\\n' + shelf.map((e) => e.outerHTML.slice(0, 6000)).join('\\n----\\n');
        """

    /// Blocks anything reaching GitHub's own handlers or /notifications, then presses the visible Done button.
    private static let pressDone = """
        function block(event) {
          event.preventDefault();
          event.stopImmediatePropagation();
          window.lgtmDebugLeak = 'submit ' + event.target.getAttribute('action');
        }
        window.addEventListener('submit', block, true);
        document.addEventListener('submit', block, true);
        const originalFetch = window.fetch;
        window.fetch = function (input) {
          const url = input instanceof Request ? input.url : String(input);
          if (url.includes('/notifications/')) {
            window.lgtmDebugLeak = 'fetch ' + url;
            return Promise.reject(new Error('blocked'));
          }
          return originalFetch.apply(this, arguments);
        };
        const originalOpen = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open = function (method, url) {
          if (String(url).includes('/notifications/')) {
            window.lgtmDebugLeak = 'xhr ' + url;
            throw new Error('blocked');
          }
          return originalOpen.apply(this, arguments);
        };
        const form = [...document.querySelectorAll('form')]
          .find((f) => (f.getAttribute('action') || '').startsWith('/notifications/beta/archive') && f.offsetParent !== null);
        if (!form) return 'no visible Done form';
        form.querySelector('button[type=submit]').click();
        return form.getAttribute('action');
        """
}

private extension MainWindowState {
    /// A PR opens as a review in the review's page; an issue in the inbox's.
    func webView(for subject: InboxSubject) -> WKWebView {
        subject.reviewTarget == nil ? inboxPage.webView : page.webView
    }
}
