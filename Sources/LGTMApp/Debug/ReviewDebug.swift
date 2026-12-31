import AppKit
import Foundation

/// `review:<target>`, `cleanup:<target>`, `snapshot:<target>`, `send:<cwd>:<text>` and `deliver:<session id>:<cwd>:<text>`.
@MainActor
enum ReviewDebug {
    static func run(_ command: String, app: DebugApp) async -> Bool {
        if let target = DebugCommands.target(in: command, after: "review:") {
            await printReview(for: target)
        } else if let target = DebugCommands.target(in: command, after: "cleanup:") {
            await printCleanup(of: target)
        } else if let target = DebugCommands.target(in: command, after: "snapshot:") {
            do {
                try await snapshot(target, app: app)
            } catch {
                print("error: \(error)")
            }
        } else if command.hasPrefix("send:") {
            await sendLive(String(command.dropFirst("send:".count)))
        } else if command.hasPrefix("deliver:") {
            await deliver(String(command.dropFirst("deliver:".count)))
        } else {
            return false
        }
        return true
    }

    private static func printReview(for target: ReviewTarget) async {
        do {
            let context = try await ReviewContext.resolve(target)
            print("title: \(context.title)\nbranch: \(context.branch) base: \(context.baseRef)")
            print("repo: \(context.repoPath ?? "-") workdir: \(context.workingDirectory ?? "-") session: \(context.sessionId ?? "-")")
            for mode in [DiffMode.full, .sinceLastReview] {
                let diff = try await DiffLoader.load(context, mode: mode)
                let files = diff.patch.components(separatedBy: "\ndiff --git ").count - (diff.patch.isEmpty ? 1 : 0)
                print("[\(mode.rawValue)] -> \(diff.mode.rawValue): \(diff.source), \(files) files, \(diff.patch.utf8.count) bytes, since-last-review available: \(diff.canShowSinceLastReview)")
            }
            let draft = ReviewDraft.load(for: target)
            print("----- formatted review -----")
            print(ReviewFormatter.message(
                for: context, overall: draft.overallComment, comments: draft.pendingComments, followUps: draft.pendingFollowUps,
                threads: draft.comments, access: ClaudeAccess.chosen(for: target) ?? .edit))
        } catch {
            print("error: \(error)")
        }
    }

    private static func printCleanup(of target: ReviewTarget) async {
        do {
            let context = try await ReviewContext.resolve(target)
            let cleanup = try await PublishCleanup.run(context, names: await NamedBranch.load())
            print("known names:\n\(cleanup.material.names.map { $0.line(from: cleanup.material.repo) }.joined(separator: "\n"))")
            print("title: \(cleanup.title == context.title ? "unchanged" : cleanup.title)")
            print("body: \(cleanup.body == context.body ? "unchanged" : "\n" + cleanup.body)")
            print("commit mentions: \(cleanup.answer.commitMentions)\ncode mentions: \(cleanup.answer.codeMentions)")
            print("squash message:\n\(cleanup.squashMessage ?? "-")")
        } catch {
            print("error: \(error.userMessage)")
        }
    }

    private static func sendLive(_ argument: String) async {
        let parts = argument.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return print("usage: LGTM_DEBUG=send:<cwd>:<text>") }
        let context = ReviewContext(
            target: .trial("debug"), title: "debug", body: "", branch: "", baseRef: "", repoPath: nil,
            workingDirectory: parts[0], sessionId: nil, reviewedHead: nil, pullRequest: nil, trial: nil)
        do {
            let session = try await LiveSessionDelivery().send(parts[1], to: context)
            print("sent to \(session.displayName) (pid \(session.pid), session \(session.sessionId))")
        } catch {
            print("error: \(error.userMessage)")
        }
    }

    /// The full review delivery to session <session id> working in <cwd>, then its run's state until it settles.
    private static func deliver(_ argument: String) async {
        let parts = argument.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count == 3 else { return print("usage: LGTM_DEBUG=deliver:<session id>:<cwd>:<text>") }
        let context = ReviewContext(
            target: .trial("debug"), title: "debug", body: "", branch: "", baseRef: "", repoPath: nil,
            workingDirectory: parts[1], sessionId: parts[0], reviewedHead: nil, pullRequest: nil, trial: nil)
        let result: DeliveryResult
        do {
            result = try await LiveSessionDelivery().deliver(parts[2], to: context)
        } catch {
            return print("error: \(error.userMessage)")
        }
        print("delivered: \(result)")
        guard case .background(let run) = result else { return }
        let tracker = BackgroundRunTracker()
        tracker.track(run.jobId, app: run.owner)
        var last: BackgroundState?
        let deadline = Date.now.addingTimeInterval(DebugEnvironment.wait ?? 180)
        while Date.now < deadline {
            let state = tracker.states[run.jobId]
            if state != last {
                print("state: \(state.map { "\($0)" } ?? "-")")
                fflush(stdout)
                last = state
            }
            if state == .idle || state == .gone { break }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// The main window on `target`: a comment typed on a trial, a PR's Conversation then Changes; LGTM_DEBUG_SEND and
    /// LGTM_DEBUG_HANDLE go on from there.
    /// The find bar on a match, Next Comment, then Space on the page, which folds the file at the top.
    private static func snapshotKeyboard(_ text: String, window: NSWindow, state: MainWindowState) async throws {
        state.finder.show()
        state.finder.text = text
        state.finder.find()
        try await Task.sleep(for: .seconds(1))
        print("find “\(text)”: \(state.finder.notFound ? "not found" : "found")")
        try await DebugSnapshot.capture(window, name: "find", webView: state.page.webView)
        state.finder.close()
        state.stepComment(1)
        try await Task.sleep(for: .seconds(0.5))
        let space = "document.body.dispatchEvent(new KeyboardEvent('keydown', { key: ' ', bubbles: true })); return [...state.collapsed].length"
        let folded = try await state.page.webView.callAsyncJavaScript(space, arguments: [:], contentWorld: .page)
        print("files folded after Space: \(folded ?? "nil")")
        try await DebugSnapshot.capture(window, name: "space", webView: state.page.webView)
    }

    private static func snapshot(_ target: ReviewTarget, app: DebugApp) async throws {
        let store = app.store
        let hub = app.hub
        GitHubWrites.dryRun = true
        ReviewModel.keepsPicksInMemory = true
        store.replyStore.start()
        await app.loadProjectState()
        if case .pullRequest(let ref) = target, store.listedPR(target) == nil {
            store.remotePRs.append(try await remoteDraft(repo: ref.repo, number: ref.number))
        }
        hub.navigation.selection = target
        let state = MainWindowState()
        let window = DebugSnapshot.window(app.mainWindow(state), size: NSSize(width: DebugEnvironment.width, height: DebugEnvironment.height))
        let model = hub.model(for: target)
        try await DebugSnapshot.wait(seconds: 60) { (model.diff != nil && !model.files.isEmpty) || model.errorMessage != nil }
        guard model.diff != nil else { throw DebugError.failed(model.errorMessage ?? "no diff") }
        await hub.refresh()
        try await Task.sleep(for: .seconds(1.5))
        print("files: \(model.files.count), current file: \(model.currentFileIndex.map(String.init) ?? "-"), status: \(hub.status(for: target))")
        if case .trial = target, !DebugEnvironment.opensStackMenu {
            let cards = try await state.page.webView.callAsyncJavaScript(
                simulatedComment, arguments: ["commentText": DebugEnvironment.comment], contentWorld: .page)
            print("comment cards on page: \(cards ?? "nil"), model comments: \(model.comments.map(\.location))")
        }
        if DebugEnvironment.opensStackMenu {
            _ = try await state.page.webView.callAsyncJavaScript(
                "document.getElementById('main').scrollTop = 0; openMenu('stack')", arguments: [:], contentWorld: .page)
        }
        if model.pullRequestRef != nil {
            try await snapshotPanes(model, window: window, state: state)
            if DebugEnvironment.snapshotsDestinations { try await snapshotDestinations(model, window: window, state: state) }
        } else {
            try await DebugSnapshot.capture(window, name: "review", webView: state.page.webView)
        }
        if let text = DebugEnvironment.find { try await snapshotKeyboard(text, window: window, state: state) }
        if DebugEnvironment.togglesHandled, let pr = store.handleablePR(target) {
            guard DebugEnvironment.usesCopy else { return print("LGTM_DEBUG_HANDLE needs LGTM_HOME, to keep the real database untouched") }
            let before = store.attentionTargets.count
            store.toggleHandled([pr])
            let after = store.handleablePR(target)?.handled == true
            print("toggled handled: \(pr.handled) -> \(after), attention \(before) -> \(store.attentionTargets.count)")
            try await Task.sleep(for: .seconds(1))
            try await DebugSnapshot.capture(window, name: "handled", webView: state.page.webView)
        }
        guard let send = DebugEnvironment.send else { return }
        try await sendReview(model, live: send == "live", window: window, state: state)
    }

    /// Sends the pending review, printed unless `live`, then with LGTM_DEBUG_WAIT waits for and snapshots the replies.
    private static func sendReview(_ model: ReviewModel, live: Bool, window: NSWindow, state: MainWindowState) async throws {
        if !live { ReviewDeliveries.current = PrintDelivery() }
        let sent = await model.sendReview()
        printDelivery(model, sent: sent)
        guard let wait = DebugEnvironment.wait, wait > 0 else { return }
        await waitForReplies(model, beyond: model.draft.delivery?.replyCountAtSend ?? 0, seconds: wait)
        try await DebugSnapshot.capture(window, name: "replied", webView: state.page.webView)
        guard let followUp = DebugEnvironment.followUp, let thread = model.comments.first(where: \.isSent) else { return }
        let before = model.replies.count
        model.addFollowUp(to: thread.id, text: followUp, sendNow: false)
        await model.sendFollowUps(on: thread.id)
        printDelivery(model, sent: model.draft.pendingFollowUps.isEmpty)
        await waitForReplies(model, beyond: before, seconds: wait)
        try await DebugSnapshot.capture(window, name: "followup", webView: state.page.webView)
    }

    /// The Conversation view once its timeline loads, then Changes.
    private static func snapshotPanes(_ model: ReviewModel, window: NSWindow, state: MainWindowState) async throws {
        try await DebugSnapshot.wait(seconds: 30) { model.conversation.conversation != nil || model.conversation.errorMessage != nil }
        let conversation = model.conversation.conversation
        print("conversation: \(conversation?.items.count ?? 0) items, \(conversation?.unresolvedThreads ?? 0) unresolved, error: \(model.conversation.errorMessage ?? "-")")
        for item in conversation?.items.prefix(12) ?? [] {
            print("  \(item.at.formatted(date: .abbreviated, time: .shortened)) \(item.kind.rawValue) \(item.actor?.login ?? "-")\(item.actor?.isBot == true ? " [bot]" : "") \(item.verdict ?? "") threads: \(item.threads.count) commits: \(item.commits.count)")
        }
        state.show(.conversation, for: model)
        try await Task.sleep(for: .seconds(1.5))
        let webView = state.page.webView
        if DebugEnvironment.expandsConversation {
            _ = try await webView.callAsyncJavaScript(expandAll, arguments: [:], contentWorld: .page)
        }
        if let scroll = DebugEnvironment.scroll {
            _ = try await webView.callAsyncJavaScript(
                "document.getElementById('main').scrollTop = Number(scroll)", arguments: ["scroll": scroll], contentWorld: .page)
        }
        let overflowing = try await webView.callAsyncJavaScript(overflowCheck, arguments: [:], contentWorld: .page)
        print("timeline cards with content past their edge: \(overflowing ?? "-")")
        try await DebugSnapshot.capture(window, name: "conversation", webView: webView)
        if DebugEnvironment.opensWebPane {
            try await snapshotWebPane(model, window: window, state: state)
        }
        state.show(.changes, for: model)
        try await Task.sleep(for: .seconds(1))
        try await DebugSnapshot.capture(window, name: "changes", webView: webView)
    }

    /// A comment typed on the diff, then the toolbar and send sheet with Claude and with GitHub picked; ends with a
    /// dry-run GitHub review, which prints the request it would send.
    private static func snapshotDestinations(_ model: ReviewModel, window: NSWindow, state: MainWindowState) async throws {
        guard DebugEnvironment.usesCopy else { return print("LGTM_DEBUG_DESTINATION needs LGTM_HOME: it saves a comment") }
        state.show(.changes, for: model)
        try await Task.sleep(for: .seconds(1))
        _ = try await state.page.webView.callAsyncJavaScript(
            simulatedComment, arguments: ["commentText": DebugEnvironment.comment], contentWorld: .page)
        print("destination by default: \(model.destination.rawValue), pending: \(model.draft.pendingComments.map(\.location))")
        for destination in ReviewDestination.allCases {
            model.setDestination(destination)
            DebugUI.reviewVerdict = destination == .github ? "COMMENT" : nil
            try await Task.sleep(for: .seconds(1))
            if let comment = model.draft.pendingComments.first { state.page.call("jumpToComment", comment.id) }
            try await Task.sleep(for: .seconds(0.5))
            try await DebugSnapshot.capture(window, name: "send-\(destination.rawValue)-diff", webView: state.page.webView)
            state.sheet = .send
            try await DebugSnapshot.wait(seconds: 5) { window.attachedSheet != nil }
            try await Task.sleep(for: .seconds(1))
            if let sheet = window.attachedSheet {
                try await DebugSnapshot.capture([DebugSnapshot.Shot(name: "send-\(destination.rawValue)-sheet", window: sheet)])
            }
            state.sheet = nil
            try await Task.sleep(for: .seconds(1))
        }
        let submitted = await model.submitGitHubReview(event: .comment)
        print("dry-run GitHub review: \(submitted ? "ok" : model.errorMessage ?? "failed"), pending left: \(model.draft.pendingComments.count)")
    }

    /// Clicks the timeline's first "Open on GitHub" and snapshots the page it opens over the review.
    private static func snapshotWebPane(_ model: ReviewModel, window: NSWindow, state: MainWindowState) async throws {
        let clicked = try await state.page.webView.callAsyncJavaScript(
            "const link = document.querySelector('a.gh'); if (link) link.click(); return link ? link.href : null",
            arguments: [:], contentWorld: .page)
        print("clicked: \(clicked ?? "no link")")
        try await DebugSnapshot.wait(seconds: 20) { state.isShowingWebPage(of: model) && !state.reviewBrowser.isLoading }
        print("web page: \(state.reviewBrowser.currentURL?.absoluteString ?? "-"), shown: \(state.isShowingWebPage(of: model))")
        try await Task.sleep(for: .seconds(1))
        try await DebugSnapshot.capture(window, name: "webpane", webView: state.reviewBrowser.webView)
        state.closeWebPage()
        try await Task.sleep(for: .seconds(1))
        print("back to review: \(!state.isShowingWebPage(of: model))")
    }

    /// Clicks line 2 of the longest file, shift-clicks line 4 (or its last line), types a comment and saves it.
    private static let simulatedComment = """
        const counts = [...document.querySelectorAll('section.file')].map((s) => s.querySelectorAll('tr.line').length);
        const longest = counts.indexOf(Math.max(...counts));
        function rows() { return document.querySelectorAll(`tr.line[data-f="${longest}"]`); }
        const last = counts[longest] - 1;
        rows()[Math.min(1, last)].dispatchEvent(new MouseEvent('click', { bubbles: true }));
        rows()[Math.min(3, last)].dispatchEvent(new MouseEvent('click', { bubbles: true, shiftKey: true }));
        document.getElementById('new-text').value = commentText;
        document.querySelector('[data-action="save-new"]').click();
        rows()[0].dispatchEvent(new MouseEvent('click', { bubbles: true }));
        return document.querySelectorAll('.comment').length;
        """

    /// Each click re-renders its section, so find the next folded body every time.
    private static let expandAll = """
        for (let i = 0; i < 100; i++) {
          const button = [...document.querySelectorAll('button.more')].find((b) => b.textContent === 'Show more');
          if (!button) break;
          button.click();
        }
        """

    /// Counts timeline cards with a descendant drawn past their right edge.
    /// Counts cards with something past their right edge, as laid out and squeezed to 360px.
    private static let overflowCheck = """
        const timeline = document.getElementById('timeline');
        const counts = [];
        for (const width of ['', '360px']) {
          timeline.style.maxWidth = width;
          counts.push([...document.querySelectorAll('.tl-card')].filter((card) => {
            const edge = card.getBoundingClientRect().right;
            return [...card.querySelectorAll('*')].some((e) => e.getBoundingClientRect().right > edge + 0.5);
          }).length);
        }
        timeline.style.maxWidth = '';
        return `${counts[0]}, ${counts[1]} at 360px`;
        """

    private static func printDelivery(_ model: ReviewModel, sent: Bool) {
        let record = model.draft.delivery
        print("sent: \(sent), route: \(record?.route.rawValue ?? "-"), session: \(record?.sessionName ?? "-") \(model.deliverySessionId ?? "-"), job: \(record?.run?.jobId ?? "-"), failure: \(record?.failure ?? "-")")
        fflush(stdout)
    }

    private static func waitForReplies(_ model: ReviewModel, beyond count: Int, seconds: Double) async {
        try? await DebugSnapshot.wait(seconds: seconds) { model.replies.count > count }
        // Claude may append a reply per comment; give the rest a moment.
        try? await Task.sleep(for: .seconds(3))
        print("replies: \(model.replies.map { "[\($0.comment ?? "overall")] \($0.body.prefix(120))" }), phase: \(String(describing: model.deliveryPhase))")
        fflush(stdout)
    }

    /// A draft that isn't the user's own, so it can be snapshotted read-only.
    private static func remoteDraft(repo: String, number: Int) async throws -> RemotePR {
        let json = try await Shell.run(["gh", "pr", "view", "\(number)", "-R", repo, "--json", "title,url,headRefName,updatedAt"])
        let view = try StateCoding.decoder().decode(DraftView.self, from: Data(json.utf8))
        return RemotePR(
            repo: repo, number: number, title: view.title, url: view.url, headRef: view.headRefName, isDraft: true,
            section: .draft, updatedAt: view.updatedAt)
    }

    private struct DraftView: Decodable {
        var title: String
        var url: URL
        var headRefName: String
        var updatedAt: Date
    }
}

/// Prints instead of delivering, so debug runs leave the clipboard and sessions alone.
private struct PrintDelivery: ReviewDelivery {
    func deliver(_ message: String, to context: ReviewContext) async throws -> DeliveryResult {
        print("----- delivered -----\n\(message)\n---------------------")
        return .live(name: "debug", sessionId: context.sessionId ?? "none", jobId: nil)
    }
}
