import AppKit
import SwiftUI

/// The sidebar's rows in an `NSTableView` of our own. SwiftUI's List changed its table's rows and selection at once, from
/// inside the table's callbacks, and rows that woke, merged or left with the selection stayed drawn over the others.
/// Here `Coordinator.apply` is the only place either changes: the rows first, then the selection.
///
/// The table always changes at once, and `slide` animates only what is drawn. AppKit's own row animations move the row
/// views themselves, and left some out of place for good.
///
/// The phone keeps SwiftUI's List: it has no selection there and isn't an NSTableView.
struct SidebarTable: NSViewRepresentable {
    let rows: [SidebarRow]
    @Binding var selection: Set<SidebarSelection>
    /// Off while the user types a search, which replaces most rows at every key.
    var animates = true
    /// The height of the filter bar over its last rows, which SwiftUI keeps to its own views.
    var bottomInset: CGFloat = 0
    let content: (SidebarRow, _ isSelected: Bool) -> AnyView
    let menu: (Set<SidebarSelection>) -> AnyView
    /// A plain click on the only selected row, which changes no selection. The phone needs none: a tap there always opens.
    let reselect: (SidebarSelection) -> Void
    /// Return or a double-click.
    let open: (Set<SidebarSelection>) -> Void
    /// The arrow keys on a project or group.
    let setExpanded: (SidebarRow, Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        context.coordinator.environment = context.environment
        return context.coordinator.scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.environment = context.environment
        context.coordinator.table = self
        if scrollView.additionalSafeAreaInsets.bottom != bottomInset { scrollView.additionalSafeAreaInsets.bottom = bottomInset }
        context.coordinator.applySoon()
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.tableView.dataSource = nil
        coordinator.tableView.delegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        fileprivate(set) var table: SidebarTable
        /// The window's, for the rows' views: each is in a hosting view of its own, which inherits none of it.
        fileprivate(set) var environment = EnvironmentValues()
        let scrollView = NSScrollView()
        let tableView = SidebarTableView()
        /// The rows the table shows, which are `table.rows` once applied.
        private(set) var rows: [SidebarRow] = []
        /// What the table was told, exact but for the `unmeasured` ones.
        private var heights: [SidebarRow.ID: CGFloat] = [:]
        /// Out of view, with a height from before their content or the width changed; measured a few at a time.
        private var unmeasured: Set<SidebarRow.ID> = []
        /// Rows on screen whose new height the table is about to be told, and whether it changed by itself.
        private var reported: [SidebarRow.ID: Bool] = [:]
        private var isMeasuring = false
        private var measuredWidth: CGFloat = 0
        private var isApplying = false
        private var isScheduled = false
        private var hasAppeared = false
        private lazy var sizer = NSHostingController(rootView: SidebarCellContent(cell: SidebarCellModel(), coordinator: self))

        init(_ table: SidebarTable) {
            self.table = table
            super.init()
            // AppKit's guesses for the rows out of view, corrected later, left visible rows overlapping.
            UserDefaults.standard.register(defaults: ["NSTableViewCanEstimateRowHeights": false])
            let column = NSTableColumn(identifier: .init("sidebar"))
            column.resizingMask = .autoresizingMask
            tableView.addTableColumn(column)
            tableView.style = .sourceList
            tableView.headerView = nil
            tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
            tableView.allowsMultipleSelection = true
            tableView.allowsTypeSelect = false
            tableView.intercellSpacing = NSSize(width: 3, height: 0)
            tableView.backgroundColor = .clear
            tableView.focusRingType = .none
            tableView.setAccessibilityLabel("Sidebar")
            tableView.coordinator = self
            tableView.dataSource = self
            tableView.delegate = self
            tableView.target = self
            tableView.doubleAction = #selector(openClicked)
            scrollView.documentView = tableView
            scrollView.drawsBackground = false
            scrollView.hasVerticalScroller = true
            scrollView.autohidesScrollers = true
        }

        // MARK: - Changes

        /// Applies the latest rows and selection on the next run loop turn: outside SwiftUI's update, and the table's own
        /// callbacks. It waits while the mouse is down or a menu is open, so no row moves under them.
        func applySoon() {
            guard hasAppeared else { return apply(animated: false) }
            guard !isScheduled else { return }
            isScheduled = true
            RunLoop.main.perform(inModes: [.default, .modalPanel]) {
                MainActor.assumeIsolated {
                    self.isScheduled = false
                    if NSEvent.pressedMouseButtons == 0 {
                        self.apply(animated: self.table.animates)
                    } else {
                        self.perform(#selector(self.applyAfterPress), with: nil, afterDelay: 0.05)
                    }
                }
            }
        }

        @objc private func applyAfterPress() { applySoon() }

        private func apply(animated: Bool) {
            guard !isApplying else { return }
            isApplying = true
            defer { isApplying = false }
            let old = rows, new = table.rows
            if old != new {
                hasAppeared = true
                let changes = RowChange.changes(from: old.map(\.id), to: new.map(\.id))
                let previous = Dictionary(uniqueKeysWithValues: old.map { ($0.id, $0) })
                // A row's height comes from its content alone, so one that didn't change keeps it.
                let changed = new.filter { row in previous[row.id].map { $0 != row } ?? false }.map(\.id)
                unmeasured.formUnion(changed.filter { heights[$0] != nil })
                slide(animated && !old.isEmpty) {
                    rows = new
                    tableView.beginUpdates()
                    for change in changes {
                        switch change {
                        case .remove(let row): tableView.removeRows(at: [row])
                        case .insert(let row): tableView.insertRows(at: [row])
                        case .move(let from, let to): tableView.moveRow(at: from, to: to)
                        }
                    }
                    tableView.endUpdates()
                    measureVisible()
                }
                let kept = Set(new.map(\.id))
                heights = heights.filter { kept.contains($0.key) }
                unmeasured.formIntersection(kept)
                measureRestSoon()
            }
            let selection = table.selection
            let selected = IndexSet(rows.indices.filter { rows[$0].selection.map(selection.contains) ?? false })
            if tableView.selectedRowIndexes != selected { tableView.selectRowIndexes(selected, byExtendingSelection: false) }
            refreshCells()
        }

        /// Makes the changes at once, then draws each row sliding from where it was; the new ones fade in.
        private func slide(_ animated: Bool, _ changes: () -> Void) {
            let slides = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            let old = slides ? offsets() : [:]
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                context.allowsImplicitAnimation = false
                changes()
                tableView.layoutSubtreeIfNeeded()
            }
            guard slides else { return }
            let height = scrollView.contentView.bounds.height
            tableView.enumerateAvailableRowViews { view, index in
                guard let view = view as? SidebarRowView, let row = rows[safe: index] else { return }
                if let from = old[row.id] {
                    view.slide(by: min(max(from - offset(ofRow: index), -height), height))
                } else {
                    view.fadeIn()
                }
            }
        }

        /// Where each row is drawn in the scroll view, which a shorter table can scroll by itself.
        private func offsets() -> [SidebarRow.ID: CGFloat] {
            Dictionary(uniqueKeysWithValues: rows.indices.map { (rows[$0].id, offset(ofRow: $0)) })
        }

        private func offset(ofRow row: Int) -> CGFloat { tableView.rect(ofRow: row).minY - scrollView.contentView.bounds.minY }

        /// Brings the views on screen up to their rows and selection.
        private func refreshCells() {
            tableView.enumerateAvailableRowViews { view, index in
                guard rows.indices.contains(index), let cell = view.view(atColumn: 0) as? SidebarCellView else { return }
                configure(cell.model, row: rows[index], isSelected: tableView.isRowSelected(index))
            }
        }

        private func configure(_ model: SidebarCellModel, row: SidebarRow, isSelected: Bool) {
            if model.row != row { model.row = row }
            if model.isSelected != isSelected { model.isSelected = isSelected }
        }

        // MARK: - Heights

        /// A row on screen was laid out: after a resize, or at another height than the table was told, such as when a status
        /// appears under a thread's title.
        fileprivate func measured(_ height: CGFloat, of id: SidebarRow.ID, width: CGFloat) {
            guard abs(width - contentWidth) < 1, let known = heights[id] else { return }
            let grewByItself = unmeasured.remove(id) == nil
            guard abs(known - height) > 0.25 else { return }
            heights[id] = height
            if reported.isEmpty {
                RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { self.noteReported() } }
            }
            reported[id] = grewByItself
        }

        private func noteReported() {
            let ids = Set(reported.keys), animated = reported.values.allSatisfy(\.self)
            reported = [:]
            slide(animated) { noteHeights(of: ids) }
        }

        private func noteHeights(of ids: Set<SidebarRow.ID>) {
            guard !ids.isEmpty else { return }
            tableView.noteHeightOfRows(withIndexesChanged: IndexSet(rows.indices.filter { ids.contains(rows[$0].id) }))
        }

        private var contentWidth: CGFloat { tableView.tableColumns[0].width + SidebarCellView.overhang }

        /// The height the table uses. A new row's is a guess until `measureVisible` or `measureRest` gets to it.
        private func height(of row: SidebarRow) -> CGFloat {
            if let height = heights[row.id] { return height }
            let height = row.guessedHeight
            heights[row.id] = height
            unmeasured.insert(row.id)
            return height
        }

        func measure(_ row: SidebarRow) -> CGFloat {
            let model = SidebarCellModel()
            model.row = row
            sizer.rootView = SidebarCellContent(cell: model, coordinator: self, measures: false)
            return sizer.sizeThatFits(in: CGSize(width: contentWidth, height: 10_000)).height
        }

        /// Measures these rows if they need it; false when the table already had every height right.
        @discardableResult private func measureNow(_ rows: some Sequence<SidebarRow>) -> Bool {
            var changed: Set<SidebarRow.ID> = []
            for row in rows where unmeasured.remove(row.id) != nil {
                let height = measure(row)
                if heights[row.id] != height { changed.insert(row.id) }
                heights[row.id] = height
            }
            noteHeights(of: changed)
            return !changed.isEmpty
        }

        /// Rows that turn out shorter bring others into view, hence the turns.
        private func measureVisible() {
            for _ in 0..<5 {
                guard let visible = Range(tableView.rows(in: tableView.visibleRect)), measureNow(rows[visible.clamped(to: rows.indices)])
                else { return }
            }
        }

        private func measureRestSoon(after delay: TimeInterval = 0.02) {
            guard !isMeasuring, !unmeasured.isEmpty else { return }
            isMeasuring = true
            perform(#selector(measureRest), with: nil, afterDelay: delay)
        }

        /// A few milliseconds' worth, keeping the rows on screen where they are.
        @objc private func measureRest() {
            isMeasuring = false
            let first = tableView.rows(in: tableView.visibleRect).location
            let before = rows.indices.contains(first) ? offset(ofRow: first) : 0
            slide(false) { _ = measureNow(rows.lazy.filter { self.unmeasured.contains($0.id) }.prefix(4)) }
            if rows.indices.contains(first), case let shift = offset(ofRow: first) - before, abs(shift) > 0.01 {
                let clip = scrollView.contentView
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: clip.bounds.minY + shift))
                scrollView.reflectScrolledClipView(clip)
            }
            measureRestSoon()
        }

        /// The sidebar was resized, so titles may wrap differently. The rows on screen report theirs as they are laid out.
        fileprivate func widthChanged() {
            guard abs(measuredWidth - contentWidth) > 0.5 else { return }
            measuredWidth = contentWidth
            guard !rows.isEmpty else { return }
            unmeasured = Set(rows.map(\.id))
            // Once the divider rests, not at every step of its drag.
            NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(measureRest), object: nil)
            isMeasuring = false
            measureRestSoon(after: 0.5)
        }

        // MARK: - Table

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            rows.indices.contains(row) ? height(of: rows[row]) : 1
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { SidebarRowView() }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard rows.indices.contains(row) else { return nil }
            let cell = SidebarCellView(coordinator: self)
            configure(cell.model, row: rows[row], isSelected: tableView.isRowSelected(row))
            return cell
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            rows.indices.contains(row) && rows[row].selection != nil
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            // Removing a selected row changes the table's selection too, which isn't the user's doing.
            guard !isApplying else { return }
            table.selection = Set(tableView.selectedRowIndexes.compactMap { rows[$0].selection })
            refreshCells()
        }

        // MARK: - Keys and menus

        @objc private func openClicked() {
            guard rows.indices.contains(tableView.clickedRow), let clicked = rows[tableView.clickedRow].selection else { return }
            table.open([clicked])
        }

        fileprivate func clickedAgain(row: Int) {
            if let clicked = rows[safe: row]?.selection { table.reselect(clicked) }
        }

        func openSelected() { table.open(table.selection) }

        /// The arrow keys, as in an outline: right unfolds, left folds or goes to the row it is under.
        func arrow(expanding: Bool) -> Bool {
            guard tableView.selectedRowIndexes.count == 1, let row = rows[safe: tableView.selectedRow] else { return false }
            if let isExpanded = row.isExpanded, row.isFolder, isExpanded != expanding {
                table.setExpanded(row, expanding)
                return true
            }
            guard !expanding, row.level > 0,
                  let parent = rows[..<tableView.selectedRow].last(where: { $0.isFolder && $0.level < row.level })?.selection
            else { return false }
            table.selection = [parent]
            return true
        }

        /// The clicked row's menu, or the whole selection's when the row is in it.
        func menu(forRow row: Int) -> NSMenu? {
            guard let clicked = rows[safe: row]?.selection else { return nil }
            let items = table.selection.contains(clicked) ? table.selection : [clicked]
            return NSHostingMenu(rootView: table.menu(items).environment(\.self, environment))
        }
    }
}

extension Collection {
    fileprivate subscript(safe index: Index) -> Element? { indices.contains(index) ? self[index] : nil }
}

final class SidebarTableView: NSTableView {
    fileprivate weak var coordinator: SidebarTable.Coordinator?

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers.isEmpty {
            switch event.specialKey {
            case .carriageReturn?, .enter?: coordinator?.openSelected(); return
            case .leftArrow?: if coordinator?.arrow(expanding: false) == true { return }
            case .rightArrow?: if coordinator?.arrow(expanding: true) == true { return }
            default: break
            }
        }
        super.keyDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        let clicked = row(at: convert(event.locationInWindow, from: nil))
        let isPlain = event.clickCount == 1 && event.modifierFlags.isDisjoint(with: [.command, .shift, .control])
        let wasSelected = clicked >= 0 && selectedRowIndexes == [clicked]
        super.mouseDown(with: event)
        if isPlain, wasSelected { coordinator?.clickedAgain(row: clicked) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        // AppKit outlines the clicked row only for the table's own menu.
        menu = coordinator?.menu(forRow: row(at: convert(event.locationInWindow, from: nil)))
        return menu == nil ? nil : super.menu(for: event)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        coordinator?.widthChanged()
    }
}

/// Tells its cell when the highlight turns to the accent color, which the row's text and icons turn white on.
private final class SidebarRowView: NSTableRowView {
    override var isSelected: Bool { didSet { updateCell() } }
    override var isEmphasized: Bool { didSet { updateCell() } }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// Draws the row `distance` lower, then back in place. It adds to a slide still running, so they join smoothly.
    func slide(by distance: CGFloat) {
        guard abs(distance) > 0.5 else { return }
        animate("position.y", from: distance, curve: .easeOut)
    }

    /// Slow at first, while the rows it pushed away are still sliding over it.
    func fadeIn() { animate("opacity", from: -1, curve: .easeIn) }

    private func animate(_ keyPath: String, from offset: CGFloat, curve: CAMediaTimingFunctionName) {
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = offset
        animation.toValue = 0
        animation.isAdditive = true
        animation.duration = 0.22
        animation.timingFunction = CAMediaTimingFunction(name: curve)
        layer?.add(animation, forKey: nil)
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        updateCell()
    }

    private func updateCell() {
        for case let cell as SidebarCellView in subviews {
            let isProminent = isSelected && isEmphasized
            if cell.model.isProminent != isProminent { cell.model.isProminent = isProminent }
        }
    }
}

@Observable
private final class SidebarCellModel {
    var row: SidebarRow?
    var isSelected = false
    var isProminent = false
}

private final class SidebarCellView: NSView {
    /// The content's column starts after a project's chevron, which hangs a little out of the table's own cell.
    static let chevronWidth: CGFloat = 13
    static let overhang: CGFloat = 4
    let model = SidebarCellModel()
    private let hosting: NSView

    init(coordinator: SidebarTable.Coordinator) {
        let hosting = NSHostingView(rootView: SidebarCellContent(cell: model, coordinator: coordinator))
        self.hosting = hosting
        super.init(frame: .zero)
        hosting.sizingOptions = []
        hosting.safeAreaRegions = []
        hosting.frame = NSRect(x: -Self.overhang, y: 0, width: Self.overhang, height: 0)
        hosting.autoresizingMask = [.width, .height]
        addSubview(hosting)
    }

    /// Clicks on the chevron's overhang too, which AppKit keeps from views outside their superview.
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) ?? hosting.hitTest(convert(point, from: superview))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}

/// A row's SwiftUI content at its natural height, which it reports when it changes.
private struct SidebarCellContent: View {
    let cell: SidebarCellModel
    /// Gone before its rows' views when the window closes.
    weak var coordinator: SidebarTable.Coordinator?
    /// Off to size a row, which then keeps its natural height instead of filling its cell.
    var measures = true
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        if let row = cell.row, let coordinator {
            coordinator.table.content(row, cell.isSelected)
                .padding(.vertical, 4)
                .padding(.leading, SidebarCellView.chevronWidth)
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                    if measures { coordinator.measured(size.height, of: row.id, width: size.width) }
                }
                .frame(maxHeight: measures ? .infinity : nil, alignment: .top)
                .id(row.id)
                .environment(\.backgroundProminence, cell.isProminent ? .increased : .standard)
                .environment(\.colorScheme, colorScheme)
                .environment(\.controlActiveState, controlActiveState)
                .environment(\.self, coordinator.environment)
        }
    }
}
