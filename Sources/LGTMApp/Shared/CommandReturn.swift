import SwiftUI

extension View {
    /// Also triggers a dialog's default button with ⌘↩, since a focused text editor keeps Return for new lines.
    /// Goes before the button's `.disabled`, which then covers both.
    func commandReturn(perform action: @escaping () -> Void) -> some View {
        background {
            Button("", action: action)
                .keyboardShortcut(.return, modifiers: .command)
                .opacity(0)
                .accessibilityHidden(true)
        }
    }
}
