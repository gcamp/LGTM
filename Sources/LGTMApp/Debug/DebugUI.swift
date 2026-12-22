import Foundation
import Observation

/// UI states snapshots can't reach by clicking, read by the views that show them.
@MainActor
enum DebugUI {
    /// Shows every hover-only control, to compare against the plain rows.
    static var forcesHover = false
    /// Opens the sidebar's filter popover.
    static var showsFilterPopover = false
    /// Opens the Add Reviewer picker with `reviewerQuery` typed.
    static var showsReviewerPicker = false
    static var reviewerQuery = ""
    /// The review kind the send sheet starts on, e.g. APPROVE.
    static var reviewVerdict: String?
    /// Opens the inspector's label picker.
    static var showsLabelPicker = false
    /// The main window a debug run's menu bar acts on; observed, so the menus follow it as they do the focused one.
    static var focusedWindow: MainWindowState? {
        get { focus.window }
        set { focus.window = newValue }
    }
    private static let focus = Focus()

    @MainActor @Observable
    fileprivate final class Focus {
        var window: MainWindowState?
    }
}
