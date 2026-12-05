import AppKit
import SwiftUI
import TavoKit

/// Creates a local collection with an explicit destination and no implicit replacement.
struct NewCollectionSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let onCreated: (WorkspaceCollection) -> Void

    @State private var name = ""
    @State private var parent = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appending(path: "Tavo/Collections", directoryHint: .isDirectory)
    @State private var usesDefaultLocation = true
    @State private var showsAdvanced = false
    @State private var tags = ""
    @State private var isCreating = false
    @State private var problem: String?
    @FocusState private var nameFocused: Bool

    private var validation: String? { CollectionDestination.validationError(name) }
    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New Collection").font(.headline)
            TextField("Name", text: $name)
                .focused($nameFocused)
                .disabled(isCreating)
                .onSubmit { create() }
            Text("Saved in \(parent.path)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            DisclosureGroup("Advanced", isExpanded: $showsAdvanced) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Location")
                        Spacer()
                        Button("Choose Folder…", action: chooseFolder)
                    }
                    TextField("Finder tags (optional)", text: $tags)
                    Text("Separate Finder tags with commas.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.top, 8)
            }
            .disabled(isCreating)
            if let message = problem ?? (trimmedName.isEmpty ? nil : validation) {
                Text(message).font(.callout).foregroundStyle(.red)
                    .accessibilityLabel("Error: \(message)")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isCreating)
                Button(isCreating ? "Creating…" : "Create") { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isCreating || validation != nil)
            }
        }
        .padding(20)
        .frame(width: 440)
        .interactiveDismissDisabled(isCreating)
        .onAppear { nameFocused = true }
        .onChange(of: name) { problem = nil }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose Collection Location"
        panel.message = "Choose the folder where the new collection will be created."
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            parent = url
            usesDefaultLocation = false
            problem = nil
        }
    }

    private func create() {
        guard !isCreating else { return }
        if let validation { problem = validation; return }
        isCreating = true
        problem = nil
        let destination = parent.appending(path: trimmedName, directoryHint: .isDirectory)
        Task {
            do {
                if usesDefaultLocation { try await CollectionDestination.prepareDefault(parent) }
                _ = try await CollectionStore.create(at: destination, name: trimmedName)
                if let collection = await model.addCollection(at: destination) {
                    let names = tags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    if !names.isEmpty {
                        do { try await CollectionDestination.setTags(names, on: destination) }
                        catch { model.alertMessage = "The collection was created, but Finder tags could not be added: \(error.localizedDescription)" }
                    }
                    onCreated(collection)
                    dismiss()
                } else {
                    let detail = model.alertMessage ?? "The collection could not be opened."
                    model.alertMessage = nil
                    problem = "The collection was created at \(destination.path), but could not be opened: \(detail)"
                }
            } catch {
                problem = error.localizedDescription
            }
            isCreating = false
        }
    }
}

nonisolated enum CollectionDestination {
    static func validationError(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Enter a collection name." }
        if trimmed == "." || trimmed == ".." || trimmed.contains("/") || trimmed.contains(":") || trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            return "Use a name without /, : or control characters."
        }
        return nil
    }

    @concurrent static func setTags(_ tags: [String], on destination: URL) async throws {
        try (destination as NSURL).setResourceValue(tags, forKey: .tagNamesKey)
    }

    @concurrent static func prepareDefault(_ parent: URL) async throws {
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    }
}
