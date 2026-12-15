import AppKit
import Foundation

/// `snapshot:inspector:<target>`: the review's inspectors alone, which the offscreen main window leaves closed.
@MainActor
enum InspectorDebug {
    static func run(_ command: String, app: DebugApp) async -> Bool {
        guard let target = DebugCommands.target(in: command, after: "snapshot:inspector:") else { return false }
        do {
            try await snapshot(target, app: app)
        } catch {
            print("error: \(error)")
        }
        return true
    }

    private static func snapshot(_ target: ReviewTarget, app: DebugApp) async throws {
        ConversationModel.dryRun = true
        ReviewersModel.dryRun = true
        await app.loadProjectState()
        app.hub.selection = target
        // The files come from the diff page, which only the main window loads.
        let state = MainWindowState()
        let main = DebugSnapshot.window(app.mainWindow(state))
        let model = app.hub.model(for: target)
        await model.load()
        try await DebugSnapshot.wait(seconds: 60) { !model.files.isEmpty || model.errorMessage != nil }
        if let ref = model.pullRequestRef { await model.conversation.load(ref) }
        main.orderOut(nil)
        let width: CGFloat = model.pullRequestRef == nil ? 290 : 581
        let window = DebugSnapshot.window(app.inspectors(model, page: state.page), size: NSSize(width: width, height: 1100))
        try await Task.sleep(for: .seconds(2))
        try await DebugSnapshot.wait(seconds: 10) { MarkdownPages.shownPagesAreReady }
        try await DebugSnapshot.capture(window, name: "inspector")
    }
}
