import LGTMSync
import SwiftUI

/// The home screen: the Mac's sidebar, grouped the same way, then its inbox, narrowed by the status filter.
struct IndexView: View {
    @Environment(PhoneModel.self) private var model
    @State private var confirmingUnpair = false
    @AppStorage(ListFilter.storageKey) private var filter = ListFilter.all

    var body: some View {
        @Bindable var model = model
        NavigationStack(path: $model.path) {
            List {
                if let full = model.index {
                    let index = full.filtered(by: filter.statuses)
                    Section {
                        freshness(full)
                    }
                    ForEach(index.sections) { section in
                        Section(section.title) {
                            ForEach(section.items) { item in
                                NavigationLink(value: item.key) { ReviewRow(item: item) }
                                    .swipeActions(edge: .trailing) { swipeActions(item) }
                            }
                        }
                    }
                    if !index.inbox.isEmpty {
                        Section("Inbox") {
                            ForEach(index.inbox) { entry in inboxRow(entry) }
                        }
                    }
                    if index.sections.isEmpty && index.inbox.isEmpty {
                        emptyFilter(full)
                    }
                } else if let error = model.refreshError {
                    ContentUnavailableView("Can't Reach the Relay", systemImage: "wifi.exclamationmark", description: Text(error))
                } else {
                    ContentUnavailableView("Waiting for the Mac", systemImage: "laptopcomputer",
                        description: Text("Nothing published yet. Keep LGTM running on the Mac with this phone paired."))
                }
            }
            .safeAreaBar(edge: .bottom) {
                if let index = model.index { ListFilterBar(filter: $filter, index: index) }
            }
            .refreshable { await model.refresh() }
            .navigationTitle("LGTM")
            .navigationDestination(for: String.self) { key in ReviewScreen(key: key, model: model) }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        model.showsActivity = true
                    } label: {
                        Label("Activity", systemImage: model.waitingCount > 0 ? "clock.badge" : "clock")
                    }
                }
                ToolbarItem(placement: .secondaryAction) {
                    Button("Unpair", systemImage: "iphone.slash", role: .destructive) { confirmingUnpair = true }
                }
            }
            .sheet(isPresented: $model.showsActivity) { ActivityView() }
            .confirmationDialog("Unpair from the Mac?", isPresented: $confirmingUnpair, titleVisibility: .visible) {
                Button("Unpair", role: .destructive) { model.unpair() }
            } message: {
                Text("The key and everything downloaded are removed. Pair again from the Mac's Settings › iPhone.")
            }
        }
    }

    private func freshness(_ index: RemoteIndex) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(index.macName), \(index.generatedAt.formatted(.relative(presentation: .named)))")
                .font(.subheadline)
            if let error = model.refreshError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
    }

    private func emptyFilter(_ index: RemoteIndex) -> some View {
        ContentUnavailableView {
            Label(filter == .unread ? "All Read" : "Nothing Matches", systemImage: "line.3.horizontal.decrease.circle")
        } description: {
            Text(index.sections.isEmpty && index.inbox.isEmpty ? "The Mac has nothing listed." : "No review is \(filter.title).")
        } actions: {
            Button("Show All") { filter = .all }
        }
        .listRowBackground(Color.clear)
    }

    @ViewBuilder private func swipeActions(_ item: RemoteIndex.Item) -> some View {
        if item.isSnoozed {
            Button("Unsnooze", systemImage: "bell") { model.queue(.unsnooze, on: item.key, title: item.title) }
        } else {
            Button("Snooze", systemImage: "moon.zzz") {
                model.queue(.snooze(until: SnoozePreset.tomorrow.date(from: .now)), on: item.key, title: item.title)
            }
            .tint(.indigo)
        }
        if let handled = item.can.handled, !handled {
            Button("Handled", systemImage: "checkmark.seal") { model.queue(.setHandled(true), on: item.key, title: item.title) }
                .tint(.green)
        }
    }

    @ViewBuilder private func inboxRow(_ entry: RemoteIndex.InboxEntry) -> some View {
        let row = InboxRow(entry: entry)
            .swipeActions(edge: .trailing) {
                Button("Done", systemImage: "checkmark") { model.markDone(entry) }.tint(.purple)
            }
        if let key = entry.reviewKey {
            NavigationLink(value: key) { row }
        } else if let url = entry.url {
            Link(destination: url) { row }.foregroundStyle(.primary)
        } else {
            row
        }
    }
}

/// A review: blue dot while unread, accent while it needs the user, then what the Mac's row says about Claude and snoozes.
struct ReviewRow: View {
    let item: RemoteIndex.Item

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle()
                .fill(item.isUnread ? Color.blue : item.needsAttention ? Color.accentColor : .clear)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title).lineLimit(2)
                HStack(spacing: 6) {
                    Text(item.subtitle)
                    if let status = item.status { Text("· \(status)") }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                if item.unreadReplies > 0 || item.backFromSnooze {
                    HStack(spacing: 10) {
                        UnreadRepliesLabel(count: item.unreadReplies)
                        if item.backFromSnooze {
                            HStack(spacing: 4) {
                                Circle().frame(width: 6, height: 6)
                                Text("Back from snooze")
                            }
                            .foregroundStyle(.tint)
                        }
                    }
                    .font(.caption)
                }
            }
            Spacer(minLength: 0)
            if item.isSnoozed { Image(systemName: "moon.zzz").foregroundStyle(.secondary) }
        }
        .opacity(item.isSnoozed ? 0.6 : 1)
    }
}

struct InboxRow: View {
    let entry: RemoteIndex.InboxEntry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle()
                .fill(entry.isUnread ? Color.blue : .clear)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.title).lineLimit(2)
                Text(entry.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                UnreadRepliesLabel(count: entry.unreadReplies).font(.caption)
            }
        }
    }
}

/// Claude's replies not read on the Mac, as its sidebar shows them.
struct UnreadRepliesLabel: View {
    let count: Int

    var body: some View {
        if count > 0 {
            HStack(spacing: 4) {
                Image(systemName: "text.bubble.fill")
                Text(count == 1 ? "1 new reply" : "\(count) new replies")
            }
            .foregroundStyle(.green)
        }
    }
}

/// Every action queued here, newest first, with where it stands.
struct ActivityView: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(model.actions) { ActionRow(action: $0, showsReview: true) }
                .overlay {
                    if model.actions.isEmpty {
                        ContentUnavailableView("Nothing Queued", systemImage: "tray", description: Text("Actions you take here show up until the Mac runs them."))
                    }
                }
                .refreshable { await model.refreshActions() }
                .navigationTitle("Activity")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Clear Finished") { model.clearFinished() } }
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
    }
}

struct ActionRow: View {
    let action: QueuedAction
    let showsReview: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(color)
            VStack(alignment: .leading, spacing: 2) {
                Text(showsReview ? "\(action.action.title) · \(action.reviewTitle)" : action.action.title)
                    .font(.subheadline)
                    .lineLimit(1)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
    }

    private var detail: String {
        switch action.state {
        case .unsent: action.message ?? "Not sent yet"
        case .queued: "Queued, runs when the Mac is awake"
        case .done, .failed, .refused: action.message ?? action.state.rawValue.capitalized
        }
    }

    private var symbol: String {
        switch action.state {
        case .unsent: "icloud.slash"
        case .queued: "clock"
        case .done: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        case .refused: "hand.raised.fill"
        }
    }

    private var color: Color {
        switch action.state {
        case .unsent, .queued: .secondary
        case .done: .green
        case .failed: .red
        case .refused: .orange
        }
    }
}
