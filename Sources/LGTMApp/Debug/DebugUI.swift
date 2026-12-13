import Foundation

/// UI states snapshots can't reach by clicking, read by the views that show them.
@MainActor
enum DebugUI {
    /// Shows every hover-only control, to compare against the plain rows.
    static var forcesHover = false
    /// Opens the sidebar's filter popover.
    static var showsFilterPopover = false
    /// Opens the Add Reviewer popover with `reviewerQuery` typed.
    static var showsReviewerPicker = false
    static var reviewerQuery = ""
    /// The review kind the send sheet starts on, e.g. APPROVE.
    static var reviewVerdict: String?
    /// Opens the inspector's label picker.
    static var showsLabelPicker = false
}
