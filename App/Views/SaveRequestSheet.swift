import SwiftUI
import TavoKit

/// Saving a scratch request: choose a name and a collection (or create one).
struct SaveRequestSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let editor: RequestEditor
    @Binding var selection: SidebarItem?

    @State private var name = ""
    @State private var destination: UUID?

    private var available: [WorkspaceCollection] { model.collections.filter { $0.store != nil } }

    var body: some View {
        Form {
            TextField("Name", text: $name)
            HStack {
                Picker("Collection", selection: $destination) {
                    if available.isEmpty { Text("No open collections").tag(UUID?.none) }
                    ForEach(available) { Text($0.name).tag(Optional($0.id)) }
                }
                Button("New Collection…") {
                    Task {
                        if let created = await model.presentNewCollectionPanel() { destination = created.id }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save() }
                    .disabled(destination == nil || name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .onAppear {
            name = editor.draft.name == "Untitled Request" ? suggestedName : editor.draft.name
            destination = destination ?? available.first?.id
        }
    }

    /// The last path segment of the URL, if any.
    private var suggestedName: String {
        let path = editor.draft.http.url.split(separator: "?").first.map(String.init) ?? ""
        return URL(string: path)?.lastPathComponent.removingPercentEncoding.flatMap { $0 == "/" || $0.isEmpty ? nil : $0 } ?? "Untitled Request"
    }

    private func save() {
        guard let destination else { return }
        var document = editor.draft
        document.name = name.trimmingCharacters(in: .whitespaces)
        editor.draft.name = document.name
        dismiss()
        Task {
            if let item = await model.commit(PendingSave(document: document, collection: destination, folder: nil), from: editor) {
                selection = item
            }
        }
    }
}
