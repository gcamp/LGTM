import LGTMSync
import SwiftUI

extension TrialPriority {
    var bars: Image { Image(systemName: "cellularbars", variableValue: barValue) }
}

struct ListFilterBar: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isSearching) private var isSearching
    @Binding var filter: SidebarFilter
    @Binding var sort: SidebarSort
    @State private var showingFilters = false
    let index: RemoteIndex

    var body: some View {
        ViewThatFits(in: .horizontal) {
            bar(padding: 12)
            bar(padding: 8)
            bar(padding: 5, showsCounts: false)
        }
        .padding(4)
        .sheet(isPresented: $showingFilters) {
            FilterSheet(filter: $filter, sort: $sort, index: index)
        }
        // The system search field's own cap in landscape and margins in portrait, where it widens above the keyboard.
        .frame(maxWidth: 440)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, isSearching ? 8 : 28)
        .padding(.bottom, 4)
    }

    /// Packed tighter, then without counts, when a chosen status or a narrow phone leaves less room.
    private func bar(padding: CGFloat, showsCounts: Bool = true) -> some View {
        HStack(spacing: 4) {
            ForEach(FilterPreset.allCases, id: \.self) { preset in
                presetButton(preset, padding: padding, showsCount: showsCounts)
            }
            Spacer(minLength: 0)
            filterButton
        }
    }

    private func presetButton(_ preset: FilterPreset, padding: CGFloat, showsCount: Bool) -> some View {
        let selected = preset.isSelected(in: filter)
        let count = preset == .all || !showsCount ? 0 : index.count(matching: preset.filter.statuses)
        return Button {
            preset.apply(to: &filter)
        } label: {
            HStack(spacing: 5) {
                Text(preset.title)
                if count > 0 {
                    Text("\(count)").monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .font(.subheadline.weight(.medium))
            .lineLimit(1)
            .foregroundStyle(selected ? .primary : .secondary)
            .padding(.horizontal, padding)
            .frame(height: 34)
            .background(.primary.opacity(selected ? 0.28 : 0), in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(preset == .needsMeNow ? "Needs Me Now" : preset.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var filterButton: some View {
        let choices = filter.customChoices
        return Button {
            showingFilters = true
        } label: {
            if choices.isEmpty {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.title2)
                    .frame(width: 40, height: 34)
            } else {
                let limit = choices.count > 3 ? 2 : choices.count
                HStack(spacing: 3) {
                    ForEach(choices.prefix(limit), id: \.self) { choice in
                        switch choice {
                        case .status(let status):
                            let glyph = Glyph(status: status, scheme: scheme)
                            Image(systemName: glyph.symbol).foregroundStyle(glyph.color)
                        case .priority(let priority):
                            priority.bars.foregroundStyle(.secondary)
                        }
                    }
                    if choices.count > limit { Text("+\(choices.count - limit)").monospacedDigit() }
                }
                .font(.caption.weight(.semibold))
                .fixedSize()
                .padding(.horizontal, 8)
                .frame(height: 34)
                .background(Color.accentColor.opacity(0.14), in: .capsule)
            }
        }
        .accessibilityLabel("Filter and Sort")
        .accessibilityValue(filter.isActive ? filter.summary : "All")
    }
}

private struct FilterSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Binding var filter: SidebarFilter
    @Binding var sort: SidebarSort
    let index: RemoteIndex

    var body: some View {
        NavigationStack {
            List {
                Section("Priority") {
                    ForEach(TrialPriority.allCases, id: \.self) { priority in
                        let count = index.sections.lazy.flatMap(\.items).count { $0.priority == priority }
                        choice(priority.title, icon: priority.bars, count: count, value: priority, selection: $filter.priorities)
                    }
                }
                Section {
                    Picker("Sort by", selection: $sort) {
                        ForEach(SidebarSort.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                }
                ForEach(SidebarStatus.clusters, id: \.title) { cluster in
                    Section(cluster.title) {
                        ForEach(cluster.statuses, id: \.self) { status in
                            let glyph = Glyph(status: status, scheme: scheme)
                            choice(status.title, icon: Image(systemName: glyph.symbol), color: glyph.color,
                                   count: index.count(matching: [status]), value: status, selection: $filter.statuses)
                        }
                    }
                }
            }
            .navigationTitle("Filter and Sort")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Clear") { filter = SidebarFilter() }.disabled(!filter.isActive)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func choice<Value: Hashable>(
        _ title: String, icon: Image, color: Color = .secondary, count: Int, value: Value, selection: Binding<Set<Value>>
    ) -> some View {
        let selected = selection.wrappedValue.contains(value)
        return Button {
            if selected { selection.wrappedValue.remove(value) } else { selection.wrappedValue.insert(value) }
        } label: {
            HStack {
                icon.foregroundStyle(color).frame(width: 24).accessibilityHidden(true)
                Text(title).foregroundStyle(.primary)
                Spacer()
                Text("\(count)").monospacedDigit().foregroundStyle(.secondary)
                Image(systemName: "checkmark").foregroundStyle(.tint).opacity(selected ? 1 : 0)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
