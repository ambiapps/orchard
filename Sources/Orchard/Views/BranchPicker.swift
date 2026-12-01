import SwiftUI

/// Which branches match what the user typed: every word of the query, in any order and case,
/// appears somewhere in the name ("dark mode" finds `feature/dark-mode`). Keeps the list's order.
enum BranchFilter {
    static func matches(_ query: String, in branches: [String]) -> [String] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return branches }
        return branches.filter { branch in
            words.allSatisfy { branch.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }
}

/// A form row that picks a branch from a popover with a search field, since a repository can
/// have hundreds of branches and a menu can't be searched.
struct BranchPicker: View {
    let title: String
    @Binding var selection: String?
    let branches: [String]
    /// The label of the `nil` choice; without one, `nil` only shows as `placeholder` until a branch is chosen.
    var noneLabel: String?
    var placeholder = "Choose…"
    var isLoading = false

    @State private var isPresented = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        LabeledContent(title) {
            Button { isPresented = true } label: {
                // Looks like the form's other pickers: the value, then a chevron in a circle.
                HStack(spacing: 6) {
                    Text(selection ?? noneLabel ?? placeholder)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(isEnabled ? .primary : .secondary)
                    if isLoading { ProgressView().controlSize(.mini) }
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .frame(width: 18, height: 18)
                        .background(.quaternary, in: Circle())
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .popover(isPresented: $isPresented, arrowEdge: .bottom) {
                BranchList(branches: branches, selection: selection, noneLabel: noneLabel) {
                    selection = $0
                    isPresented = false
                }
            }
        }
    }
}

/// The popover's content: a search field over the branches it filters. Return picks the
/// highlighted branch, the arrow keys move the highlight.
struct BranchList: View {
    let branches: [String]
    let selection: String?
    let noneLabel: String?
    let choose: (String?) -> Void

    @State private var query: String
    @State private var highlighted: Int?
    @FocusState private var searchFocused: Bool

    init(branches: [String], selection: String?, noneLabel: String?, query: String = "",
         choose: @escaping (String?) -> Void) {
        self.branches = branches
        self.selection = selection
        self.noneLabel = noneLabel
        self.choose = choose
        _query = State(initialValue: query)
    }

    /// The rows shown: the `nil` choice (while nothing is typed) and the matching branches.
    private var rows: [String?] {
        let matches = BranchFilter.matches(query, in: branches).map(Optional.some)
        return noneLabel != nil && query.isEmpty ? [nil] + matches : matches
    }

    var body: some View {
        let rows = rows
        VStack(spacing: 0) {
            TextField("Search Branches", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .padding(8)
                .onSubmit { if let row = highlightedRow(in: rows) { choose(row) } }
                .onKeyPress(.downArrow) { move(1, in: rows) }
                .onKeyPress(.upArrow) { move(-1, in: rows) }
                .onChange(of: query) { highlighted = nil }
            Divider()
            if rows.isEmpty {
                Text(branches.isEmpty ? "No branches" : "No branch matches “\(query)”")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                                Button { choose(row) } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "checkmark")
                                            .opacity(row == selection ? 1 : 0)
                                        Text(row ?? noneLabel ?? "")
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .contentShape(Rectangle())
                                    .foregroundStyle(index == highlightedIndex(in: rows) ? Color.white : .primary)
                                    .background(index == highlightedIndex(in: rows) ? Color.accentColor : .clear,
                                                in: RoundedRectangle(cornerRadius: 4))
                                }
                                .buttonStyle(.plain)
                                .id(index)
                                .onHover { if $0 { highlighted = index } }
                            }
                        }
                        .padding(4)
                    }
                    .onChange(of: highlighted) { if let highlighted { proxy.scrollTo(highlighted) } }
                }
                .frame(maxHeight: 320)
            }
        }
        .frame(width: 300)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { searchFocused = true }
    }

    /// The highlight, defaulting to the chosen row, or the first match while searching.
    private func highlightedIndex(in rows: [String?]) -> Int? {
        if let highlighted, rows.indices.contains(highlighted) { return highlighted }
        if query.isEmpty { return rows.firstIndex(of: selection) }
        return rows.isEmpty ? nil : 0
    }

    private func highlightedRow(in rows: [String?]) -> String?? {
        highlightedIndex(in: rows).map { rows[$0] }
    }

    private func move(_ step: Int, in rows: [String?]) -> KeyPress.Result {
        guard !rows.isEmpty else { return .handled }
        let current = highlightedIndex(in: rows) ?? (step > 0 ? -1 : rows.count)
        highlighted = min(max(current + step, 0), rows.count - 1)
        return .handled
    }
}
