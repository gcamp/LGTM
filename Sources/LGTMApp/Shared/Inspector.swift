import SwiftUI

/// The inspector's column, laid out like GitHub's PR sidebar: sections stacked with a hairline between them.
struct InspectorPane<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        // The scroll view drew its inset under the toolbar twice but hit-tested it once, so clicks landed a row low:
        // ignore that inset and pad by it instead.
        GeometryReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Group(subviews: content) { sections in
                        ForEach(sections) { section in
                            if section.id != sections.first?.id { Divider() }
                            section
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
                .padding(.top, proxy.safeAreaInsets.top)
            }
            .ignoresSafeArea(.container, edges: .top)
        }
    }
}

/// The rows' leading icon or avatar column, and the gap before their text.
enum InspectorMetrics {
    static let icon: CGFloat = 20
    static let spacing: CGFloat = 7
}

/// A quiet title, its count and an optional edit button, over compact rows.
struct InspectorSection<Accessory: View, Content: View>: View {
    let title: String
    var count: Int?
    /// A second line under the title, e.g. what the activity is counted since.
    var detail: String?
    /// What a click anywhere on the header row does, e.g. open the section's picker; it also lights the accessory.
    var headerAction: (() -> Void)?
    @ViewBuilder let accessory: Accessory
    @ViewBuilder let content: Content
    @State private var isHeaderHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if let count, count > 0 {
                        Text("\(count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 4)
                    accessory.environment(\.inspectorHeaderHovered, isHeaderHovered)
                }
                .frame(minHeight: 20)
                .contentShape(.rect)
                .onTapGesture { headerAction?() }
                .onHover { isHeaderHovered = headerAction != nil && $0 }
                .accessibilityAddTraits(.isHeader)
                if let detail {
                    Text(detail).font(.caption).foregroundStyle(.tertiary).lineLimit(2)
                }
            }
            content
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
    }
}

extension InspectorSection where Accessory == EmptyView {
    init(_ title: String, count: Int? = nil, detail: String? = nil, @ViewBuilder content: () -> Content) {
        self.init(title: title, count: count, detail: detail, headerAction: nil, accessory: { EmptyView() }, content: content)
    }
}

extension InspectorSection {
    init(
        _ title: String, count: Int? = nil, detail: String? = nil, headerAction: (() -> Void)? = nil,
        @ViewBuilder content: () -> Content, @ViewBuilder accessory: () -> Accessory
    ) {
        self.init(title: title, count: count, detail: detail, headerAction: headerAction, accessory: accessory, content: content)
    }
}

/// A section header's icon button, e.g. the gear that edits labels; brightens on hover.
struct InspectorHeaderButton: View {
    let title: String
    let systemImage: String
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.inspectorHeaderHovered) private var isHeaderHovered

    var body: some View {
        let lit = isHovered || isHeaderHovered
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.callout.weight(.medium))
                .foregroundStyle(lit ? .primary : .secondary)
                .frame(width: 22, height: 20)
                .background(.primary.opacity(lit ? 0.08 : 0), in: .rect(cornerRadius: 5))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(title)
        .accessibilityLabel(title)
    }
}

/// A section header's button that opens its inline picker, and turns into an × that closes it.
struct InspectorPickerButton: View {
    let title: String
    let systemImage: String
    @Binding var isOpen: Bool

    var body: some View {
        InspectorHeaderButton(title: isOpen ? "Done" : title, systemImage: isOpen ? "xmark" : systemImage) { isOpen.toggle() }
    }
}

extension View {
    /// The box an inline picker sits in under its section's header.
    func inspectorPicker() -> some View {
        background(.background.opacity(0.6), in: .rect(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
    }
}

extension EnvironmentValues {
    /// Whether the pointer is over a clickable section header, so its button lights as if hovered itself.
    @Entry var inspectorHeaderHovered = false
}

/// What an empty section says, e.g. "No reviewers".
struct InspectorPlaceholder: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text).foregroundStyle(.secondary)
    }
}

/// A row whose trailing controls show only while the pointer is over it.
struct InspectorHoverRow<Content: View, Controls: View>: View {
    @ViewBuilder let content: Content
    @ViewBuilder let controls: Controls
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: InspectorMetrics.spacing) {
            content
            Spacer(minLength: 4)
            controls.revealed(isHovered)
        }
        .frame(minHeight: 20)
        .contentShape(.rect)
        .onHover { isHovered = $0 }
    }
}

/// A row that acts on click, e.g. scrolls the diff to a file; tinted while hovered or while it is the one in view.
struct InspectorClickableRow<Content: View>: View {
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder let content: Content
    @State private var isHovered = false

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(fill, in: .rect(cornerRadius: 6))
            .contentShape(.rect)
            .onTapGesture(perform: action)
            .onHover { isHovered = $0 }
            .padding(.horizontal, -6)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction(.default, action)
    }

    private var fill: Color {
        if isSelected { return Color.accentColor.opacity(0.16) }
        return .primary.opacity(isHovered ? 0.06 : 0)
    }
}
