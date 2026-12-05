import SwiftUI
import TavoKit

/// Saving a scratch request: choose a name, a collection (or create one) and a folder.
struct SaveRequestSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let editor: RequestEditor
    let session: WindowSession

    @State private var name = ""
    @State private var destination: UUID?
    @State private var folder: UUID?
    @State private var creatingCollection = false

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
                    creatingCollection = true
                }
            }
            if let snapshot = destination.flatMap(model.collection)?.snapshot, !snapshot.folders.isEmpty {
                Picker("Folder", selection: $folder) {
                    Text("Top level").tag(UUID?.none)
                    ForEach(snapshot.folders.sorted { $0.directoryPath < $1.directoryPath }) { folder in
                        Text(folder.directoryPath).tag(Optional(folder.id))
                    }
                }
            }
        }
        .sheet(isPresented: $creatingCollection) {
            NewCollectionSheet { destination = $0.id }
        }
        .onChange(of: destination) { folder = nil }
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
            destination = destination ?? editor.variableCollection ?? available.first?.id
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
            await model.commit(PendingSave(document: document, collection: destination, folder: folder), from: editor)
        }
    }
}
