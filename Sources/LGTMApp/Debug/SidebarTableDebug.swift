import AppKit
import SwiftUI

/// `sidebar-table`: clicks, keys and menus on the sidebar's table, in a window offscreen with plain rows. Not a unit test:
/// AppKit's events stop the test runner's run loop, which ends the suite early as if it had passed.
@MainActor
final class SidebarTableDebug {
    static func run(_ command: String) async -> Bool {
        guard command == "sidebar-table" else { return false }
        guard let checks = await SidebarTableDebug() else {
            print("no sidebar table")
            return true
        }
        await checks.run()
        return true
    }

    @Observable
    final class Model {
        var rows: [SidebarRow] = []
        var selection: Set<SidebarSelection> = []
        var opened: [Set<SidebarSelection>] = []
        var reselected: [SidebarSelection] = []
        var expanded: [SidebarRow.ID: Bool] = [:]
        var pressed: [SidebarRow.ID] = []
    }

    private struct Root: View {
        @Bindable var model: Model

        var body: some View {
            SidebarTable(
                rows: model.rows, selection: $model.selection,
                content: { row, _ in AnyView(RowContent(row: row, model: model)) },
                menu: { items in AnyView(Button("\(items.count) selected") {}) },
                reselect: { model.reselected.append($0) }, open: { model.opened.append($0) },
                setExpanded: { model.expanded[$0.id] = $1 })
        }
    }

    /// A row as tall as its title is long, with a button at its trailing edge.
    private struct RowContent: View {
        let row: SidebarRow
        let model: Model

        var body: some View {
            SidebarIndented(row: row, setExpanded: { model.expanded[row.id] = $0 }) {
                HStack {
                    Text("Row").frame(height: height)
                    Spacer()
                    Button("Press") { model.pressed.append(row.id) }.frame(width: 60)
                }
            }
        }

        private var height: CGFloat {
            if case .inbox(let item) = row.content { CGFloat(30 + item.title.count) } else { 30 }
        }
    }

    private let model = Model()
    private let window: DebugSnapshot.KeyWindow
    private let table: SidebarTableView
    private var failures = 0

    private init?() async {
        model.rows = [Self.project("a"), Self.inbox("one"), Self.inbox("two"), Self.inbox("three")]
        let window = DebugSnapshot.window(Root(model: model), size: NSSize(width: 300, height: 600), type: DebugSnapshot.KeyWindow.self)
        guard let window = window as? DebugSnapshot.KeyWindow else { return nil }
        self.window = window
        try? await Task.sleep(for: .milliseconds(500))
        guard let table = Self.table(in: window.contentView) else { return nil }
        self.table = table
        // Only activates the window.
        window.click(NSPoint(x: 100, y: 5))
        await settle()
    }

    private func run() async {
        await click(row: 1)
        check("a click selects its row", model.selection == [.inbox("one")])
        check("which isn't a click on the selected row", model.reselected == [])
        await click(row: 1)
        check("a click on the selected row says so", model.reselected == [.inbox("one")] && model.selection == [.inbox("one")])
        await click(row: 3, modifiers: .command)
        check("⌘-click adds a row", model.selection == [.inbox("one"), .inbox("three")])
        await click(row: 1)
        await click(row: 3, modifiers: .shift)
        check("⇧-click selects through a row", model.selection == [.inbox("one"), .inbox("two"), .inbox("three")])
        window.click(NSPoint(x: 100, y: 20))
        await settle()
        check("a click below the rows keeps the selection", model.selection.count == 3)
        check("nor is a click with a modifier or on one of several", model.reselected == [.inbox("one")])
        model.selection = []
        await settle()

        await click(row: 1, x: table.bounds.width - 45)
        check("a button in a row is pressed", model.pressed == [.inbox("one")])
        for x in [CGFloat(12.5), 18, 24] {
            model.expanded = [:]
            await click(row: 0, x: x)
            check("the chevron folds from \(x)", model.expanded == [.project("a"): false])
        }
        check("neither selects the row", model.selection == [])

        await click(row: 2)
        await press(36, "\r")
        check("Return opens the selection", model.opened == [[.inbox("two")]])
        await click(row: 1, count: 2)
        check("a double-click opens its row", model.opened == [[.inbox("two")], [.inbox("one")]])
        model.expanded = [:]
        await click(row: 0)
        await press(123, "\u{F702}")
        check("the left arrow folds a project", model.expanded == [.project("a"): false])
        await press(125, "\u{F701}")
        check("the down arrow selects the next row", model.selection == [.inbox("one")])

        model.selection = [.inbox("one"), .inbox("two")]
        await settle()
        check("a selected row's menu is the selection's", menuTitles(row: 1) == ["2 selected"])
        check("another row's menu is its own", menuTitles(row: 3) == ["1 selected"])
        check("no menu below the rows", menuTitles(row: -1) == nil)

        let height = table.rect(ofRow: 1).height
        model.rows[1] = Self.inbox("one", title: String(repeating: "long", count: 10))
        await settle()
        check("a row grows with its content", table.rect(ofRow: 1).height == height + 40)
        model.selection = [.inbox("gone")]
        await settle()
        check("a selection the table doesn't list is kept", model.selection == [.inbox("gone")] && table.selectedRow == -1)
        model.selection = [.inbox("two"), .inbox("three")]
        await settle()
        model.rows.removeAll { $0.id == .inbox("two") }
        await settle()
        check("removing a selected row leaves the selection to the app", model.selection == [.inbox("two"), .inbox("three")])
        model.selection = []
        model.rows.insert(SidebarRow(content: .section(.inbox, count: 3, badge: 0, badgeHelp: ""), isExpanded: true), at: 0)
        await settle()
        await click(row: 0)
        check("a header can't be selected", model.selection == [])
        print(failures == 0 ? "all fine" : "\(failures) failed")
        window.orderOut(nil)
    }

    private func check(_ what: String, _ passed: Bool) {
        if !passed { failures += 1 }
        print(passed ? "ok     \(what)" : "FAILED \(what): selected \(model.selection), opened \(model.opened), expanded \(model.expanded)")
        fflush(stdout)
    }

    private func click(row: Int, x: CGFloat = 90, modifiers: NSEvent.ModifierFlags = [], count: Int = 1) async {
        window.click(table.convert(NSPoint(x: x, y: table.rect(ofRow: row).midY), to: nil), modifiers: modifiers, count: count)
        await settle()
    }

    private func press(_ keyCode: UInt16, _ characters: String) async {
        window.makeFirstResponder(table)
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: keyCode > 100 ? [.numericPad, .function] : [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: keyCode)
        if let event { table.keyDown(with: event) }
        await settle()
    }

    /// Past the double-click interval, so the next click is one of its own.
    private func settle() async { try? await Task.sleep(for: .seconds(NSEvent.doubleClickInterval + 0.1)) }

    private func menuTitles(row: Int) -> [String]? {
        let menu = (table.delegate as? SidebarTable.Coordinator)?.menu(forRow: row)
        menu?.update()
        return menu?.items.map(\.title)
    }

    private static func inbox(_ id: String, title: String = "") -> SidebarRow {
        SidebarRow(content: .inbox(InboxItem(
            id: id, reason: "mention", kind: .pullRequest, title: title, repo: "o/r", url: URL(string: "https://github.com/o/r")!,
            updatedAt: .distantPast, unread: true)))
    }

    private static func project(_ id: String) -> SidebarRow {
        let group = ProjectGroup(project: Project(id: id, name: id, createdAt: .distantPast), items: [])
        return SidebarRow(content: .project(group, SidebarTail([], statuses: [:], needsUser: [], filtering: false)), isExpanded: true)
    }

    private static func table(in view: NSView?) -> SidebarTableView? {
        (view as? SidebarTableView) ?? view?.subviews.lazy.compactMap { table(in: $0) }.first
    }
}
