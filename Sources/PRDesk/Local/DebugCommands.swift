import AppKit
import Foundation
import SwiftUI
import WebKit

/// PRDESK_DEBUG=review:<target> prints the diff and formatted review; snapshot:<target> renders the main window offscreen
/// with <target> selected, comments on a trial and writes /tmp/prdesk-snapshot-*.png. PRDESK_DEBUG_SEND=1 then prints the
/// review, =live really delivers it; PRDESK_DEBUG_WAIT=<s> waits for Claude's reply and PRDESK_DEBUG_FOLLOWUP=<text> replies;
/// watch prints live trials; send:<cwd>:<text> delivers <text> live to the only session in <cwd>; handled-check
/// exercises the handled-mark rules on synthetic PRs. <target> is trial:<id> or pr:<owner/name>#<n>.
@MainActor
enum DebugCommands {
    static func runIfRequested(store: AppStore, trialStore: TrialStore, poller: PRPoller, hub: ReviewHub, projects: ProjectStore) {
        guard let command = ProcessInfo.processInfo.environment["PRDESK_DEBUG"] else { return }
        Task {
            if command == "watch" {
                await watch(store: store, trialStore: trialStore)
            } else if command.hasPrefix("review:"), let target = parseTarget(String(command.dropFirst("review:".count))) {
                await printReview(for: target)
            } else if command.hasPrefix("snapshot:"), let target = parseTarget(String(command.dropFirst("snapshot:".count))) {
                await snapshot(target, store: store, poller: poller, hub: hub, projects: projects)
            } else if command == "handled-check" {
                checkHandledRules()
            } else if command.hasPrefix("send:") {
                await sendLive(String(command.dropFirst("send:".count)))
            } else {
                print("Unknown PRDESK_DEBUG command: \(command)")
            }
            exit(0)
        }
    }

    private static func parseTarget(_ string: String) -> ReviewTarget? {
        if string.hasPrefix("trial:") { return .trial(String(string.dropFirst("trial:".count))) }
        guard string.hasPrefix("pr:") else { return nil }
        let parts = string.dropFirst("pr:".count).split(separator: "#")
        guard parts.count == 2, let number = Int(parts[1]) else { return nil }
        return .pullRequest(repo: String(parts[0]), number: number)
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
                threads: draft.comments))
        } catch {
            print("error: \(error)")
        }
    }

    private static func sendLive(_ argument: String) async {
        let parts = argument.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return print("usage: PRDESK_DEBUG=send:<cwd>:<text>") }
        let context = ReviewContext(
            target: .trial("debug"), title: "debug", body: "", branch: "", baseRef: "", repoPath: nil,
            workingDirectory: parts[0], sessionId: nil, reviewedHead: nil, pullRequest: nil, trial: nil)
        do {
            let session = try await LiveSessionDelivery().send(parts[1], to: context)
            print("sent to \(session.displayName) (pid \(session.pid), session \(session.sessionId))")
        } catch {
            print("error: \((error as? LocalizedError)?.errorDescription ?? String(describing: error))")
        }
    }

    private static func checkHandledRules() {
        let review = Date(timeIntervalSince1970: 1_800_000_000)
        let record = HandledRecord(reviewSubmittedAt: review, headOid: "aaa", handledAt: review)
        let pushed = syntheticPR(1, section: .changesRequested, requestedAt: review, head: "bbb")
        let rereviewed = syntheticPR(2, section: .changesRequested, requestedAt: review.addingTimeInterval(60), head: "aaa")
        let ciFailing = syntheticPR(3, section: .ciFailing, requestedAt: review, head: "aaa")
        let records = [pushed.id: record, rereviewed.id: record, ciFailing.id: record, "o/r#99": record]
        let result = HandledReviews.reconcile([pushed, rereviewed, ciFailing], records: records)
        let handled = Set(result.prs.filter(\.handled).map(\.id))
        let checks: [(String, Bool)] = [
            ("new commit alone keeps it handled", handled.contains(pushed.id) && result.records[pushed.id] != nil),
            ("newer review reopens it", !handled.contains(rereviewed.id) && result.reopened == [rereviewed.id]),
            ("reopened record is dropped", result.records[rereviewed.id] == nil),
            ("handled only applies in Changes requested", !handled.contains(ciFailing.id) && result.records[ciFailing.id] != nil),
            ("closed PR record is pruned", result.records["o/r#99"] == nil),
            ("handled PR leaves the attention count", !result.prs[0].needsAttention && result.prs[1].needsAttention),
            ("record without a date reopens on any review", HandledRecord(reviewSubmittedAt: nil, headOid: nil, handledAt: review).isSuperseded(by: review)),
            ("no outstanding review keeps it", !record.isSuperseded(by: nil)),
        ]
        for (name, passed) in checks { print("\(passed ? "PASS" : "FAIL") \(name)") }
    }

    private static func syntheticPR(_ number: Int, section: PRSection, requestedAt: Date, head: String) -> RemotePR {
        RemotePR(
            repo: "o/r", number: number, title: "PR \(number)", url: URL(string: "https://github.com/o/r/pull/\(number)")!,
            headRef: "b\(number)", isDraft: false, section: section, updatedAt: requestedAt, headOid: head,
            changesRequestedAt: requestedAt)
    }

    private static func watch(store: AppStore, trialStore: TrialStore) async {
        let seconds = Double(ProcessInfo.processInfo.environment["PRDESK_DEBUG_SECONDS"] ?? "") ?? 20
        trialStore.start()
        var last: [LocalTrial]?
        let deadline = Date.now.addingTimeInterval(seconds)
        while Date.now < deadline {
            if store.localTrials != last {
                last = store.localTrials
                print("trials: \(store.localTrials.map { "\($0.id) “\($0.title)”" })")
                fflush(stdout)
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Clicks line 2 of the longest file, shift-clicks line 4, types a comment and saves it, then snapshots.
    private static let simulatedComment = """
        const counts = [...document.querySelectorAll('section.file')].map((s) => s.querySelectorAll('tr.line').length);
        const longest = counts.indexOf(Math.max(...counts));
        function rows() { return document.querySelectorAll(`tr.line[data-f="${longest}"]`); }
        rows()[1].dispatchEvent(new MouseEvent('click', { bubbles: true }));
        rows()[3].dispatchEvent(new MouseEvent('click', { bubbles: true, shiftKey: true }));
        document.getElementById('new-text').value = commentText;
        document.querySelector('[data-action="save-new"]').click();
        rows()[0].dispatchEvent(new MouseEvent('click', { bubbles: true }));
        return document.querySelectorAll('.comment').length;
        """

    private static func snapshot(_ target: ReviewTarget, store: AppStore, poller: PRPoller, hub: ReviewHub, projects: ProjectStore) async {
        do {
            store.replyStore.start()
            store.localTrials = await TrialStore.loadLiveTrials()
            store.remotePRs = (try? await GitHubClient.fetchOpenPRs()) ?? []
            if case .pullRequest(let repo, let number) = target, !store.remotePRs.contains(where: { $0.repo == repo && $0.number == number }) {
                store.remotePRs.append(try await remoteDraft(repo: repo, number: number))
            }
            hub.selection = target
            let state = MainWindowState()
            let root = MainWindow(state: state).environment(store).environment(poller).environment(hub).environment(projects)
            let hosting = NSHostingController(rootView: root)
            hosting.sceneBridgingOptions = .all
            let window = NSWindow(
                contentRect: NSRect(x: -4000, y: 0, width: 1500, height: 920),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.contentViewController = hosting
            window.setContentSize(NSSize(width: 1500, height: 920))
            window.orderBack(nil)

            let model = hub.model(for: target)
            let deadline = Date.now.addingTimeInterval(60)
            while (model.diff == nil || model.files.isEmpty) && model.errorMessage == nil && Date.now < deadline {
                try await Task.sleep(for: .milliseconds(200))
            }
            guard model.diff != nil else { throw ReviewError.missingTrial(model.errorMessage ?? "no diff") }
            await hub.refresh()
            try await Task.sleep(for: .seconds(1.5))
            print("files: \(model.files.count), current file: \(model.currentFileIndex.map(String.init) ?? "-"), status: \(hub.status(for: target))")
            let environment = ProcessInfo.processInfo.environment
            if case .trial = target {
                let text = environment["PRDESK_DEBUG_COMMENT"] ?? "Simulated comment"
                let cards = try await state.page.webView.callAsyncJavaScript(
                    simulatedComment, arguments: ["commentText": text], contentWorld: .page)
                print("comment cards on page: \(cards ?? "nil"), model comments: \(model.comments.map(\.location))")
            }
            try await captureBoth(window, state: state, name: "")
            guard let send = environment["PRDESK_DEBUG_SEND"] else { return }
            if send != "live" { ReviewDeliveries.current = PrintDelivery() }
            let sent = await model.sendReview()
            printDelivery(model, sent: sent)
            let wait = Double(environment["PRDESK_DEBUG_WAIT"] ?? "") ?? 0
            guard wait > 0 else { return }
            await waitForReplies(model, beyond: model.draft.delivery?.replyCountAtSend ?? 0, seconds: wait)
            try await captureBoth(window, state: state, name: "replied-")
            guard let followUp = environment["PRDESK_DEBUG_FOLLOWUP"], let thread = model.comments.first(where: \.isSent) else { return }
            let before = model.replies.count
            model.addFollowUp(to: thread.id, text: followUp, sendNow: false)
            await model.sendFollowUps(on: thread.id)
            printDelivery(model, sent: model.draft.pendingFollowUps.isEmpty)
            await waitForReplies(model, beyond: before, seconds: wait)
            try await captureBoth(window, state: state, name: "followup-")
        } catch {
            print("error: \(error)")
        }
    }

    private static func captureBoth(_ window: NSWindow, state: MainWindowState, name: String) async throws {
        for (appearanceName, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(800))
            try await capture(window, webView: state.page.webView, to: "/tmp/prdesk-snapshot-\(name)\(appearanceName).png")
        }
        print("wrote /tmp/prdesk-snapshot-\(name){light,dark}.png")
    }

    private static func printDelivery(_ model: ReviewModel, sent: Bool) {
        let record = model.draft.delivery
        print("sent: \(sent), route: \(record?.route.rawValue ?? "-"), session: \(record?.sessionName ?? "-") \(model.deliverySessionId ?? "-"), job: \(record?.run?.jobId ?? "-"), failure: \(record?.failure ?? "-")")
        fflush(stdout)
    }

    private static func waitForReplies(_ model: ReviewModel, beyond count: Int, seconds: Double) async {
        let deadline = Date.now.addingTimeInterval(seconds)
        while model.replies.count <= count && Date.now < deadline {
            try? await Task.sleep(for: .seconds(1))
        }
        // Claude may append a reply per comment; give the rest a moment.
        try? await Task.sleep(for: .seconds(3))
        print("replies: \(model.replies.map { "[\($0.comment ?? "overall")] \($0.body.prefix(120))" }), phase: \(String(describing: model.deliveryPhase))")
        fflush(stdout)
    }

    /// A draft that isn't the user's own, so it can be snapshotted read-only.
    private static func remoteDraft(repo: String, number: Int) async throws -> RemotePR {
        struct View: Decodable {
            var title: String
            var url: URL
            var headRefName: String
            var updatedAt: Date
        }
        let json = try await Shell.run(["gh", "pr", "view", "\(number)", "-R", repo, "--json", "title,url,headRefName,updatedAt"])
        let view = try StateCoding.decoder().decode(View.self, from: Data(json.utf8))
        return RemotePR(
            repo: repo, number: number, title: view.title, url: view.url, headRef: view.headRefName, isDraft: true,
            section: .draft, updatedAt: view.updatedAt)
    }

    /// The window's own drawing plus the web view, which renders out of process and `cacheDisplay` leaves blank.
    private static func capture(_ window: NSWindow, webView: WKWebView, to path: String) async throws {
        guard let frameView = window.contentView?.superview,
              let bitmap = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds)
        else { return }
        frameView.cacheDisplay(in: frameView.bounds, to: bitmap)
        let page = try await webView.takeSnapshot(configuration: nil)
        var rect = webView.convert(webView.bounds, to: frameView)
        if frameView.isFlipped { rect.origin.y = frameView.bounds.height - rect.maxY }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        page.draw(in: rect)
        NSGraphicsContext.restoreGraphicsState()
        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}

/// Prints instead of delivering, so debug runs leave the clipboard and sessions alone.
private struct PrintDelivery: ReviewDelivery {
    func deliver(_ message: String, to context: ReviewContext) async throws -> DeliveryResult {
        print("----- delivered -----\n\(message)\n---------------------")
        return .live(name: "debug", sessionId: context.sessionId ?? "none", jobId: nil)
    }
}
