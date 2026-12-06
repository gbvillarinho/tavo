import AppKit
import Foundation
import TavoKit

/// What the import sheet opens on: a chosen file or folder, or text from the clipboard, and the collection
/// that was selected (offered as the destination besides a new collection).
struct ImportSheetRequest: Identifiable {
    let id = UUID()
    let source: ImportSource
    var collection: UUID?
}

extension AppModel {
    /// Asks for a file or folder to import. Nothing is read until the sheet previews it.
    func chooseImportSource() -> ImportSource? {
        let panel = NSOpenPanel()
        panel.title = "Import"
        panel.message = "Choose a collection folder (Tavo, Bruno, Postman export) or a Postman, Insomnia, OpenAPI, HAR, .env or JSON file."
        panel.prompt = "Import"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return .url(url)
    }

    /// The clipboard's text, or `nil` if it has none.
    func clipboardImportSource() -> ImportSource? {
        guard let text = NSPasteboard.general.string(forType: .string), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return .text(text, name: "Clipboard")
    }

    /// Reads and maps the source off the main actor. Nothing is written.
    func planImport(_ source: ImportSource, credentials: ImportCredentials, takenVariableNames: Set<String>) async throws -> ImportPlan {
        try await Task.detached(priority: .userInitiated) {
            try Importer.plan(source, options: ImportOptions(credentials: credentials, takenVariableNames: takenVariableNames))
        }.value
    }

    /// Writes the import as a new collection folder in `parent`, adds it to the sidebar and stores the
    /// recognized credentials in the Keychain under the new collection.
    func importAsNewCollection(_ plan: ImportPlan, named name: String, in parent: URL, createsParent: Bool) async throws -> WorkspaceCollection {
        let destination = parent.appending(path: name, directoryHint: .isDirectory)
        let prepared = plan.prepareNewCollection(named: name)
        try await Task.detached(priority: .userInitiated) {
            if createsParent { try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true) }
            _ = try CollectionStore.createImported(prepared, at: destination)
        }.value
        // An imported Tavo collection keeps its id; if this Mac knows that id, the folder is a copy.
        guard let collection = await addCollection(at: destination, identity: .separate) else {
            let detail = alertMessage ?? "It could not be opened."
            alertMessage = nil
            throw ImportError.writeFailed("The collection was created at \(destination.path), but \(detail)")
        }
        let failed = storeImportedSecrets(prepared, in: collection, accounts: Set(prepared.secretValues.keys))
        if !failed.isEmpty { throw ImportError.writeFailed(Self.unsavedSecretsMessage(failed)) }
        return collection
    }

    /// Adds the import to an open collection in one journaled operation. Values for new secret variables go
    /// to the Keychain first and are removed again if the files can't be written; a value replacing an
    /// existing secret is stored only after the files are written, so a failure never loses the old one.
    @discardableResult
    func importIntoCollection(_ prepared: PreparedImport, collection: WorkspaceCollection) async throws -> UUID? {
        guard let store = collection.store, let snapshot = collection.snapshot else { throw ImportError.destination("The collection is no longer open.") }
        let existing = Set((snapshot.manifest.variables + snapshot.environments.flatMap(\.document.variables)).map(\.id))
        let fresh = Set(prepared.secretValues.keys).subtracting(existing)
        let failed = storeImportedSecrets(prepared, in: collection, accounts: fresh)
        guard failed.isEmpty else {
            for id in fresh { try? secrets.delete(SecretStore.account(collection: collection.id, binding: id)) }
            secretsChanged()
            throw ImportError.writeFailed(Self.unsavedSecretsMessage(failed) + " Nothing was imported.")
        }
        let added: UUID?
        do {
            added = try await store.commitImport(prepared)
        } catch {
            for id in fresh { try? secrets.delete(SecretStore.account(collection: collection.id, binding: id)) }
            secretsChanged()
            collection.snapshot = await store.snapshot
            throw error
        }
        collection.snapshot = await store.snapshot
        reconcileEditors(in: collection)
        let late = storeImportedSecrets(prepared, in: collection, accounts: Set(prepared.secretValues.keys).subtracting(fresh))
        if !late.isEmpty { throw ImportError.writeFailed("The import was added, but " + Self.unsavedSecretsMessage(late)) }
        return added
    }

    /// Fills the editor from a pasted curl command. Nothing is sent or saved; returns how to undo it, or
    /// `nil` if the text is not a curl command (it is then pasted as text).
    func pasteCurlCommand(_ text: String, into editor: RequestEditor) -> (() -> Void)? {
        guard CurlImport.looksLikeCommand(text) else { return nil }
        let result: (request: HTTPRequest, findings: [ImportFinding])
        do {
            result = try CurlImport.editorRequest(from: text)
        } catch {
            alertMessage = "The curl command was not used: \(error.localizedDescription)"
            return {}
        }
        let previous = editor.draft.http
        editor.draft.http = result.request
        let dropped = result.findings.filter { $0.severity != .info }
        if !dropped.isEmpty {
            alertMessage = "The request was filled from the curl command, except:\n" + dropped.map { "• \($0.message)" }.joined(separator: "\n")
        }
        AccessibilityNotification.Announcement("Request filled from the curl command").post()
        return { [weak editor] in editor?.draft.http = previous }
    }

    /// Stores `accounts`' values under `collection`; returns the names that failed.
    private func storeImportedSecrets(_ prepared: PreparedImport, in collection: WorkspaceCollection, accounts ids: Set<UUID>) -> [String] {
        guard !ids.isEmpty else { return [] }
        let bindings = prepared.content.manifest.variables + prepared.content.environments.flatMap(\.variables)
        var failed: [String] = []
        for (id, value) in prepared.secretValues where ids.contains(id) {
            let name = bindings.first { $0.id == id }?.name ?? "variable"
            do {
                try secrets.write(SecretStore.account(collection: collection.id, binding: id), value, "Tavo: \(name) (\(collection.name))")
            } catch {
                failed.append(name)
            }
        }
        secretsChanged()
        return failed
    }

    private static func unsavedSecretsMessage(_ names: [String]) -> String {
        "the Keychain did not accept the value of \(names.map { "“\($0)”" }.joined(separator: ", ")). The variable\(names.count == 1 ? " exists" : "s exist") without a value; set \(names.count == 1 ? "it" : "them") in Environments and Variables."
    }
}
