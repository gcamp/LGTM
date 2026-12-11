import AppKit
import Foundation
import WebKit

/// PRDESK_DEBUG=review:<target> prints the diff and formatted review; snapshot:<target> renders and comments offscreen
/// (PRDESK_DEBUG_SEND=1 also sends); watch prints live trials; send:<cwd>:<text> delivers <text> live to the only
/// session in <cwd>; handled-check exercises the handled-mark rules on synthetic PRs. <target> is trial:<id> or
/// pr:<owner/name>#<n>.
@MainActor
enum DebugCommands {
    static func runIfRequested(store: AppStore, trialStore: TrialStore) {
        guard let command = ProcessInfo.processInfo.environment["PRDESK_DEBUG"] else { return }
        Task {
            if command == "watch" {
                await watch(store: store, trialStore: trialStore)
            } else if command.hasPrefix("review:"), let target = parseTarget(String(command.dropFirst("review:".count))) {
                await printReview(for: target)
            } else if command.hasPrefix("snapshot:"), let target = parseTarget(String(command.dropFirst("snapshot:".count))) {
                await snapshot(target)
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
            print(ReviewFormatter.message(for: context, overall: draft.overallComment, comments: draft.comments))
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

    /// Clicks line 2 of the first file, shift-clicks line 4, types a comment and saves it, then snapshots.
    private static let simulatedComment = """
        function rows() { return document.querySelectorAll('tr.line[data-f="0"]'); }
        rows()[1].dispatchEvent(new MouseEvent('click', { bubbles: true }));
        rows()[3].dispatchEvent(new MouseEvent('click', { bubbles: true, shiftKey: true }));
        document.getElementById('new-text').value = 'Simulated comment';
        document.querySelector('[data-action="save-new"]').click();
        rows()[0].dispatchEvent(new MouseEvent('click', { bubbles: true }));
        return document.querySelectorAll('.comment').length;
        """

    private static func snapshot(_ target: ReviewTarget) async {
        do {
            let model = ReviewModel(target: target)
            await model.load()
            guard let diff = model.diff else { throw ReviewError.missingTrial(model.errorMessage ?? "no diff") }
            let coordinator = DiffWebView.Coordinator()
            coordinator.onEvent = { event in
                print("event \(event.type): \(event.comments?.map(\.location) ?? [])")
                if let comments = event.comments { model.updateComments(comments) }
            }
            let webView = DiffWebView.makeWebView(coordinator: coordinator)
            let window = NSWindow(contentRect: NSRect(x: -3000, y: 0, width: 1100, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = webView
            window.orderBack(nil)
            coordinator.show(DiffDocument(version: 1, patch: diff.patch, comments: ReviewDraft.load(for: target).comments))
            try await Task.sleep(for: .seconds(1.5))
            let probe = try await webView.callAsyncJavaScript(
                "return [typeof window.prdesk, document.querySelectorAll('tr.line').length, document.getElementById('main').innerHTML.length].join(',')",
                contentWorld: .page)
            print("probe: \(probe ?? "nil")")
            let cards = try await webView.callAsyncJavaScript(simulatedComment, contentWorld: .page)
            print("comment cards on page: \(cards ?? "nil")")
            for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                webView.appearance = NSAppearance(named: appearance)
                try await Task.sleep(for: .milliseconds(400))
                let image = try await webView.takeSnapshot(configuration: nil)
                if let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                    try png.write(to: URL(fileURLWithPath: "/tmp/prdesk-snapshot-\(name).png"))
                }
            }
            print("wrote /tmp/prdesk-snapshot-{light,dark}.png")
            if ProcessInfo.processInfo.environment["PRDESK_DEBUG_SEND"] != nil {
                ReviewDeliveries.current = PrintDelivery()
                print("sent: \(await model.sendReview()), status: \(model.statusMessage ?? "-"), reviewedHead: \(model.context?.reviewedHead ?? "-")")
            }
        } catch {
            print("error: \(error)")
        }
    }
}

/// Prints instead of delivering, so debug runs leave the clipboard and sessions alone.
private struct PrintDelivery: ReviewDelivery {
    func deliver(_ message: String, to context: ReviewContext) async throws -> DeliveryResult {
        print("----- delivered -----\n\(message)\n---------------------")
        return .sentToSession(name: "debug", sessionId: context.sessionId ?? "none")
    }
}
