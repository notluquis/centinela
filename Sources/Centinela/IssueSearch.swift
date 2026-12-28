import CentinelaCore
import SwiftUI

/// What is being searched for and what came back.
struct IssueSearch {
    var text = ""
    var found: [SentryIssue] = []
    var isRunning = false
    var failed = false

    var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var isActive: Bool { !trimmed.isEmpty }

    /// `nil` when nobody is searching, which is when an empty list is good news.
    var emptyMessage: String? {
        guard isActive else { return nil }
        return failed ? "The search did not go through" : "Nothing matches in the last 14 days"
    }
}

/// The row above the issue list: the search field, and the menu that filters and sorts.
struct IssueControls: View {
    let state: AppState
    @Binding var filter: IssueFilter
    @Binding var search: IssueSearch
    let filters: [IssueFilter]
    let count: (IssueFilter) -> Int
    let enterList: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            field
            menu
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .task(id: Asked(text: search.trimmed, filter: filter, shape: state.settings.queryShape)) { await run() }
    }

    private var field: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search issues", text: $search.text, prompt: Text("Title or ID"))
                .textFieldStyle(.plain)
                .onSubmit(enterList)
                .onKeyPress(.downArrow) { enterList(); return .handled }
            if !search.text.isEmpty {
                Button("Clear", systemImage: "xmark.circle.fill") { search.text = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .glassField()
    }

    /// A menu and NOT a second segmented control: Apple's guidance is to avoid focusable elements
    /// close to a segmented control, because segments select on focus rather than on click, and
    /// two touching bars stole each other's selection.
    ///
    /// One `Menu`, funnel and label together, so the funnel is part of the button instead of a
    /// dead icon beside it. The inline `Picker`s give the options their selected checkmark.
    private var menu: some View {
        Menu {
            Picker("Filter issues", selection: $filter) {
                ForEach(filters) { Text(label($0)).tag($0) }
            }
            .pickerStyle(.inline)
            Picker("Sort by", selection: Binding(
                get: { state.settings.issueSort },
                set: { state.settings.issueSort = $0 }
            )) {
                ForEach(IssueSort.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "line.3.horizontal.decrease")
                Text(label(filter))
            }
            .font(.caption)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private func label(_ option: IssueFilter) -> String {
        count(option) == 0 ? option.label : "\(option.label) (\(count(option)))"
    }

    /// Everything that makes the answer on screen the answer to another question.
    private struct Asked: Equatable {
        let text: String
        let filter: IssueFilter
        let shape: AppSettings.QueryShape
    }

    private func run() async {
        search.found = []
        search.failed = false
        search.isRunning = search.isActive
        guard search.isActive else { return }
        // Waits for a pause in the typing. The next letter cancels this task.
        guard (try? await Task.sleep(for: .milliseconds(400))) != nil else { return }
        let found = await state.search(search.trimmed, in: filter)
        guard !Task.isCancelled else { return }
        search.found = found ?? []
        search.failed = found == nil
        search.isRunning = false
    }
}
