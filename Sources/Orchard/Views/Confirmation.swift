import SwiftUI

/// An action that can't be undone, waiting for the user to confirm it. It's made when the
/// confirmation opens and keeps what it acts on, so it acts on that even if the selection or
/// the list changes while the confirmation is open.
struct Confirmation: Identifiable {
    let id = UUID()
    var title: String
    var message: String
    /// The destructive button, such as "Delete".
    var button: String
    var perform: @MainActor () -> Void
}

extension View {
    /// Shows `confirmation` as an alert with a destructive button and Cancel. Escape cancels, and
    /// the destructive button isn't the default one, so pressing Delete and then Return by accident
    /// deletes nothing. (Making Cancel the default with `.keyboardShortcut(.defaultAction)` would
    /// take Escape away from it.) Not `runModal()`, which would stop every pipeline while it's open.
    func confirming(_ confirmation: Binding<Confirmation?>) -> some View {
        alert(confirmation.wrappedValue?.title ?? "",
              isPresented: Binding(get: { confirmation.wrappedValue != nil },
                                   set: { if !$0 { confirmation.wrappedValue = nil } }),
              presenting: confirmation.wrappedValue) { pending in
            Button(pending.button, role: .destructive) { pending.perform() }
            Button("Cancel", role: .cancel) {}
        } message: { pending in
            Text(pending.message)
        }
    }
}
