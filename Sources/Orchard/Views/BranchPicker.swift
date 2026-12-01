import AppKit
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
    /// The highlighted row by its branch (`.some(nil)` is the `nil` choice), so it stays on the
    /// same branch when the list reloads while the popover is open.
    @State private var highlighted: String??
    @State private var scrollTarget: String?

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

    /// A row's identity in the scroll view; no branch name contains a NUL.
    private static func id(_ row: String?) -> String { row ?? "\u{0}" }

    var body: some View {
        let rows = rows
        let current = highlightedIndex(in: rows)
        VStack(spacing: 0) {
            BranchSearchField(text: $query, onMove: { move($0, in: rows) },
                              onSubmit: { if let current { choose(rows[current]) } })
                .padding(8)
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
                            ForEach(Array(rows.enumerated()), id: \.element) { index, row in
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
                                    .foregroundStyle(index == current ? Color.white : .primary)
                                    .background(index == current ? Color.accentColor : .clear,
                                                in: RoundedRectangle(cornerRadius: 4))
                                }
                                .buttonStyle(.plain)
                                .id(Self.id(row))
                                // Hovering only highlights; scrolling here would move rows under the pointer.
                                .onHover { if $0 { highlighted = .some(row) } }
                            }
                        }
                        .padding(4)
                    }
                    .onAppear { if let current { proxy.scrollTo(Self.id(rows[current]), anchor: .center) } }
                    .onChange(of: scrollTarget) { if let scrollTarget { proxy.scrollTo(scrollTarget) } }
                }
                .frame(maxHeight: 320)
            }
        }
        .frame(width: 300)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// The highlighted row: the one hovered or moved to if it's still listed, else the chosen
    /// row, or the first match while searching.
    private func highlightedIndex(in rows: [String?]) -> Int? {
        if let highlighted, let index = rows.firstIndex(of: highlighted) { return index }
        if query.isEmpty { return rows.firstIndex(of: selection) }
        return rows.isEmpty ? nil : 0
    }

    private func move(_ step: Int, in rows: [String?]) {
        guard !rows.isEmpty else { return }
        let current = highlightedIndex(in: rows) ?? (step > 0 ? -1 : rows.count)
        let row = rows[min(max(current + step, 0), rows.count - 1)]
        highlighted = .some(row)
        scrollTarget = Self.id(row)
    }
}

/// An `NSSearchField` that takes focus when it appears and hands the arrow keys and Return to
/// the list. A SwiftUI `TextField` can't: its field editor uses the arrows to move the caret, so
/// `onKeyPress` never sees them.
struct BranchSearchField: NSViewRepresentable {
    @Binding var text: String
    let onMove: (Int) -> Void
    let onSubmit: () -> Void

    func makeNSView(context: Context) -> NSSearchField {
        let field = FocusingSearchField()
        field.placeholderString = "Search Branches"
        field.delegate = context.coordinator
        field.sendsSearchStringImmediately = true
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    @MainActor final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: BranchSearchField
        init(parent: BranchSearchField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveDown(_:)): parent.onMove(1)
            case #selector(NSResponder.moveUp(_:)): parent.onMove(-1)
            case #selector(NSResponder.insertNewline(_:)): parent.onSubmit()
            default: return false
            }
            return true
        }
    }

    /// Becomes first responder once it's in a window: the popover's window isn't there yet
    /// when SwiftUI's `onAppear` runs.
    final class FocusingSearchField: NSSearchField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window === window else { return }
                window.makeFirstResponder(self)
            }
        }
    }
}
