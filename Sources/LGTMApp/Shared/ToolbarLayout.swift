import SwiftUI

/// The toolbar's backdrop over the detail and inspector. AppKit's own started 3pt left of the detail column, over the
/// sidebar's edge, so the window hides it and lays this over both columns, above the inspector's divider.
struct ToolbarBand: View {
    var body: some View {
        Divider()
            .background(.bar, ignoresSafeAreaEdges: .top)
            .allowsHitTesting(false)
    }
}
