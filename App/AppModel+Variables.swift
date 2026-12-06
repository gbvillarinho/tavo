import Foundation
import TavoKit

/// Where a set of variables lives.
enum VariableScope: Hashable {
    case environment(UUID)
    case collection
    case global
}

/// What to do with a credential-like value about to be written as plain text.
enum CredentialChoice {
    case ask
    case storeInKeychain
    case plainText
}

enum VariablePrompt: Identifiable {
    /// Literal values that look like credentials are about to be written to a file.
    case sensitive(names: [String], scope: VariableScope, collection: UUID?, bindings: [VariableBinding])
    /// A local override that looks like a credential, for local.json.
    case sensitiveOverride(name: String, binding: UUID, collection: UUID, value: String)
    case notice(title: String, message: String)

    var id: String {
        switch self {
        case .sensitive(let names, _, _, _): "sensitive-\(names)"
        case .sensitiveOverride(let name, _, _, _): "override-\(name)"
        case .notice(let title, let message): title + message
        }
    }
}

extension AppModel {
    // MARK: Context

    /// The collection whose variables a request uses: its own, or the one chosen for a scratch request.
    func variableCollection(for editor: RequestEditor) -> WorkspaceCollection? {
        switch editor.item {
        case .request(let id, _): collection(id)
        case .scratch: editor.variableCollection.flatMap(collection)
        }
    }

    /// The variables visible to a request right now. Used for previews and, frozen, for Send.
    func variableContext(for editor: RequestEditor) -> VariableContext {
        let collection = variableCollection(for: editor)
        return .assemble(
            collection: collection?.snapshot, environmentID: collection?.activeEnvironment,
            overrides: collection?.overrideValues ?? [:], globals: globals
        )
    }

    /// Keychain account of a binding, or `nil` for a collection binding with no collection.
    func account(for binding: UUID, owner: SecretRef.Owner, in collection: WorkspaceCollection?) -> String? {
        switch owner {
        case .global: SecretStore.account(globalBinding: binding)
        case .collection: collection.map { SecretStore.account(collection: $0.id, binding: binding) }
        }
    }

    func account(for binding: UUID, scope: VariableScope, in collection: WorkspaceCollection?) -> String? {
        account(for: binding, owner: scope == .global ? .global : .collection, in: collection)
    }

    /// Whether a secret has a value on this Mac, without reading it (no Keychain prompt). Cached; the
    /// cache is cleared whenever Tavo changes a Keychain value.
    func secretState(_ account: String?) -> SecretLookup {
        _ = secretsRevision
        guard let account else { return .missing }
        if let cached = secretPresence[account] { return cached }
        let state: SecretLookup
        do {
            state = try secrets.contains(account) ? .hidden : .missing
        } catch {
            state = .unavailable(error.message)
        }
        secretPresence[account] = state
        return state
    }

    /// The request as it would be sent now, with secrets masked and dynamic values as written.
    func preview(_ editor: RequestEditor) -> RequestResolution {
        let collection = variableCollection(for: editor)
        return variableContext(for: editor).resolve(editor.draft.http) { ref in
            secretState(account(for: ref.binding, owner: ref.owner, in: collection))
        }
    }

    func previewLookup(for editor: RequestEditor) -> (SecretRef) -> SecretLookup {
        let collection = variableCollection(for: editor)
        return { [self] ref in secretState(account(for: ref.binding, owner: ref.owner, in: collection)) }
    }

    /// Reads secret values for a send. Built on the main actor, called off it.
    func secretLookup(for collection: WorkspaceCollection?) -> @Sendable (SecretRef) -> SecretLookup {
        let store = secrets
        let localID = collection?.id
        return { ref in
            switch ref.owner {
            case .global: store.lookup(SecretStore.account(globalBinding: ref.binding))
            case .collection: localID.map { store.lookup(SecretStore.account(collection: $0, binding: ref.binding)) } ?? .missing
            }
        }
    }

    /// The request for a snippet shared outside Tavo, with the variables in effect now. Secret variables are
    /// `{{name}}` placeholders, read from the Keychain (off the main actor) only when `includingSecrets`.
    /// `usesSecrets` tells whether any secret is involved, to offer including them.
    func snippetRequest(for editor: RequestEditor, includingSecrets: Bool) async -> (request: HTTPRequest, usesSecrets: Bool, problems: [VariableProblem]) {
        let context = variableContext(for: editor)
        let http = editor.draft.http
        let lookup = previewLookup(for: editor)
        let placeholders = context.resolveWithSecretPlaceholders(http, secrets: lookup)
        let usesSecrets = placeholders.display != context.resolve(http, secrets: lookup).display
        guard includingSecrets, usesSecrets else { return (placeholders.display, usesSecrets, placeholders.problems) }
        let resolution = await Self.resolveReadingSecrets(http, in: context, secrets: secretLookup(for: variableCollection(for: editor)))
        return (resolution.request, usesSecrets, resolution.problems)
    }

    @concurrent
    nonisolated private static func resolveReadingSecrets(_ request: HTTPRequest, in context: VariableContext,
                                                          secrets: @Sendable (SecretRef) -> SecretLookup) async -> RequestResolution {
        context.resolve(request, secrets: secrets)
    }

    /// Reads one secret value because the user asked to see it.
    func reveal(_ account: String?) -> SecretLookup {
        guard let account else { return .missing }
        return secrets.lookup(account)
    }

    /// Sends a request with the variables in effect now. Unresolved variables block it; an environment
    /// that asks for confirmation asks first (`confirmed` once the user agreed).
    @discardableResult
    func send(_ editor: RequestEditor, confirmed: Bool = false) -> Task<Void, Never>? {
        guard editor.canSend else { return nil }
        let collection = variableCollection(for: editor)
        let context = variableContext(for: editor)
        let preview = context.resolve(editor.draft.http, secrets: previewLookup(for: editor))
        guard preview.canSend else {
            editor.sendProblems = preview.problems
            return nil
        }
        if !confirmed, let environment = collection?.activeEnvironmentEntry, environment.document.confirmBeforeSending {
            editor.confirmingSendIn = environment.document.name
            return nil
        }
        editor.confirmingSendIn = nil
        return editor.send(context: context, secrets: secretLookup(for: collection))
    }

    /// How a reference appears in a field: its value (masked if secret) and source, or the problem.
    func tokenInfo(_ name: String, in context: VariableContext, secrets: (SecretRef) -> SecretLookup) -> TokenInfo {
        let resolution = context.resolve("{{\(name)}}", secrets: secrets)
        if let problem = resolution.problems.first {
            return TokenInfo(status: .problem, summary: problem.description)
        }
        if name.hasPrefix("$") {
            return TokenInfo(status: .resolved, summary: "Generated when the request is sent")
        }
        let source = context.definitions(named: name).first(where: \.enabled)
            .map { $0.source.description + ($0.isLocalOverride ? ", this Mac's value" : "") } ?? ""
        return TokenInfo(status: resolution.containsSecret ? .secret : .resolved, summary: "\(resolution.display) — \(source)")
    }

    /// Names offered after `{{`: every variable visible to the request, then the dynamic values.
    func completionNames(in context: VariableContext) -> [String] {
        Array(Set(context.definitions.map(\.name))).sorted() + DynamicValues.names.map { "$" + $0 }
    }

    /// Adds a variable to a scope (from a field: a missing reference, or a selection).
    @discardableResult
    func createVariable(named name: String, value: String, secret: Bool, scope: VariableScope, in collection: WorkspaceCollection?) async -> Bool {
        let binding = VariableBinding(name: name, value: .literal(value))
        let updated = bindings(scope, in: collection) + [binding]
        if secret { return await storeInKeychain([binding.id], in: updated, scope: scope, collection: collection) }
        return await saveBindings(updated, scope: scope, in: collection)
    }

    // MARK: Editing a reference in place

    /// The plain-text value a request sends for `name` and where it comes from, so it can be edited
    /// beside the request: the binding, its scope and whether the value is this Mac's override. Nil for
    /// secrets, dynamic and temporary values, and names that nothing defines.
    struct EditableSource: Equatable {
        var binding: VariableBinding
        var scope: VariableScope
        var isLocalOverride: Bool
        var value: String
    }

    func editableSource(of name: String, for editor: RequestEditor) -> EditableSource? {
        let collection = variableCollection(for: editor)
        guard let definition = variableContext(for: editor).definitions(named: name).first(where: \.enabled),
              let id = definition.bindingID, case .text(let value) = definition.value else { return nil }
        let scope: VariableScope
        switch definition.source {
        case .global: scope = .global
        case .collection: scope = .collection
        case .environment:
            // Only the selected environment supplies values.
            guard let environment = collection?.activeEnvironment else { return nil }
            scope = .environment(environment)
        case .temporary: return nil
        }
        guard let binding = bindings(scope, in: collection).first(where: { $0.id == id }) else { return nil }
        return EditableSource(binding: binding, scope: scope, isLocalOverride: definition.isLocalOverride, value: value)
    }

    /// Writes a new value where `source` says it comes from: this Mac's override when that is what is
    /// sent, otherwise the shared binding (asking first when it looks like a credential, as anywhere else).
    @discardableResult
    func setValue(_ value: String, of source: EditableSource, in collection: WorkspaceCollection?) async -> Bool {
        guard value != source.value else { return true }
        if source.isLocalOverride {
            guard let collection else { return false }
            setOverride(value, for: source.binding, in: collection)
            return true
        }
        var all = bindings(source.scope, in: collection)
        guard let index = all.firstIndex(where: { $0.id == source.binding.id }), all[index].literal != nil else { return false }
        all[index].value = .literal(value)
        return await saveBindings(all, scope: source.scope, in: collection)
    }

    // MARK: Environment selection

    /// Collection-wide: every window and request of the collection uses it from the next Send.
    func selectEnvironment(_ id: UUID?, in collection: WorkspaceCollection) {
        guard collection.activeEnvironment != id else { return }
        collection.activeEnvironment = id
        persistLocal()
    }

    // MARK: Bindings

    func bindings(_ scope: VariableScope, in collection: WorkspaceCollection?) -> [VariableBinding] {
        switch scope {
        case .global: globals
        case .collection: collection?.snapshot?.manifest.variables ?? []
        case .environment(let id): collection?.snapshot?.environment(id)?.document.variables ?? []
        }
    }

    /// Replaces the variables of a scope in one write. New or changed literal values that look like
    /// credentials are not written as plain text unless `credentials` says so: the user is asked.
    @discardableResult
    func saveBindings(_ new: [VariableBinding], scope: VariableScope, in collection: WorkspaceCollection?, credentials: CredentialChoice = .ask) async -> Bool {
        let names = new.sensitiveNames(comparedTo: bindings(scope, in: collection))
        if !names.isEmpty {
            switch credentials {
            case .ask:
                variablePrompt = .sensitive(names: names, scope: scope, collection: collection?.id, bindings: new)
                return false
            case .storeInKeychain:
                let old = bindings(scope, in: collection)
                let ids = Set(new.filter { binding in
                    names.contains(binding.name) && binding.literal != nil
                        && old.first(where: { $0.id == binding.id }).map { $0.literal != binding.literal || $0.name != binding.name } ?? true
                }.map(\.id))
                return await storeInKeychain(ids, in: new, scope: scope, collection: collection)
            case .plainText:
                break
            }
        }
        do {
            try await write(new, to: scope, in: collection)
            return true
        } catch {
            await report(error, writing: scope, in: collection)
            return false
        }
    }

    /// Moves the literal values of `ids` to the Keychain and writes the bindings as secrets. Keychain
    /// first: if the file can't be written, the new Keychain items are removed again, so nothing is half done.
    @discardableResult
    func storeInKeychain(_ ids: Set<UUID>, in bindings: [VariableBinding], scope: VariableScope, collection: WorkspaceCollection?) async -> Bool {
        let old = self.bindings(scope, in: collection)
        var updated = bindings
        var written: [String] = []
        for index in updated.indices where ids.contains(updated[index].id) {
            guard let value = updated[index].literal, let account = account(for: updated[index].id, scope: scope, in: collection) else { continue }
            do {
                try secrets.write(account, value, keychainLabel(updated[index].name, scope: scope, in: collection))
            } catch {
                removeSecrets(written)
                variablePrompt = .notice(title: "“\(updated[index].name)” was not stored in the Keychain.",
                                         message: "\(error.message) Nothing was changed.")
                return false
            }
            written.append(account)
            updated[index].value = .secret
        }
        do {
            try await write(updated, to: scope, in: collection)
        } catch {
            removeSecrets(written)
            await report(error, writing: scope, in: collection)
            return false
        }
        secretsChanged()
        // A value that was in a shared file may still be in its Git history.
        let exposed = old.filter { binding in ids.contains(binding.id) && binding.literal.map { !$0.isEmpty } == true }.map(\.name)
        if scope != .global, !exposed.isEmpty {
            variablePrompt = .notice(
                title: "Stored in the Keychain.",
                message: "\(exposed.joined(separator: ", ")) no longer appear in the collection files. If the previous values were committed to Git, they remain in its history: consider rotating them."
            )
        }
        return true
    }

    /// Makes a secret binding plain again: the value is written to the file first, then the Keychain
    /// item is removed (a failure there leaves an unused item and is reported).
    func makePlain(_ binding: VariableBinding, scope: VariableScope, in collection: WorkspaceCollection?) async {
        let account = account(for: binding.id, scope: scope, in: collection)
        var value = ""
        switch reveal(account) {
        case .value(let text): value = text
        case .missing, .hidden: break
        case .unavailable(let reason):
            variablePrompt = .notice(title: "The value of “\(binding.name)” could not be read.", message: reason)
            return
        }
        var updated = bindings(scope, in: collection)
        guard let index = updated.firstIndex(where: { $0.id == binding.id }) else { return }
        updated[index].value = .literal(value)
        do {
            try await write(updated, to: scope, in: collection)
        } catch {
            await report(error, writing: scope, in: collection)
            return
        }
        removeSecrets(account.map { [$0] } ?? [], reportingAs: binding.name)
    }

    func deleteBinding(_ binding: VariableBinding, scope: VariableScope, in collection: WorkspaceCollection?) async {
        let updated = bindings(scope, in: collection).filter { $0.id != binding.id }
        do {
            try await write(updated, to: scope, in: collection)
        } catch {
            await report(error, writing: scope, in: collection)
            return
        }
        if binding.isSecret, let account = account(for: binding.id, scope: scope, in: collection) {
            removeSecrets([account], reportingAs: binding.name)
        }
        if let collection, collection.overrides.removeValue(forKey: binding.id.uuidString) != nil { persistLocal() }
    }

    /// Sets the value of a secret binding on this Mac. Only the Keychain changes.
    func setSecretValue(_ value: String, for binding: VariableBinding, scope: VariableScope, in collection: WorkspaceCollection?) {
        guard let account = account(for: binding.id, scope: scope, in: collection) else { return }
        do {
            try secrets.write(account, value, keychainLabel(binding.name, scope: scope, in: collection))
        } catch {
            variablePrompt = .notice(title: "“\(binding.name)” was not stored in the Keychain.", message: error.message)
        }
        secretsChanged()
    }

    /// This Mac's own value for a shared literal binding (`nil` removes it). Kept in local.json.
    func setOverride(_ value: String?, for binding: VariableBinding, in collection: WorkspaceCollection, credentials: CredentialChoice = .ask) {
        if let value, credentials == .ask, HTTPRequest.isSensitiveName(binding.name), HTTPRequest.holdsLiteralCredential(value) {
            variablePrompt = .sensitiveOverride(name: binding.name, binding: binding.id, collection: collection.id, value: value)
            return
        }
        collection.overrides[binding.id.uuidString] = value
        persistLocal()
    }

    private func write(_ bindings: [VariableBinding], to scope: VariableScope, in collection: WorkspaceCollection?) async throws {
        switch scope {
        case .global:
            globals = bindings
            persistLocal()
        case .collection:
            guard let collection, let store = collection.store, let snapshot = collection.snapshot else { throw CollectionUnavailable() }
            var manifest = snapshot.manifest
            manifest.variables = bindings
            try await store.saveManifest(manifest, basedOn: snapshot.manifestFingerprint, allowingSensitiveValues: true)
            collection.snapshot = await store.snapshot
        case .environment(let id):
            guard let collection, let store = collection.store, let entry = collection.snapshot?.environment(id) else { throw CollectionUnavailable() }
            var document = entry.document
            document.variables = bindings
            try await store.saveEnvironment(document, basedOn: entry.fingerprint, allowingSensitiveValues: true)
            collection.snapshot = await store.snapshot
        }
    }

    /// A conflict reloads the variables from disk instead of overwriting them; the user makes the edit again.
    private func report(_ error: Error, writing scope: VariableScope, in collection: WorkspaceCollection?) async {
        if case CollectionError.modifiedExternally = error, let collection {
            await refresh(collection)
            variablePrompt = .notice(title: "The variables changed outside Tavo.",
                                     message: "Your edit was not applied, so nothing was overwritten. The variables now show the version on disk; make the edit again.")
        } else {
            variablePrompt = .notice(title: "The variables could not be saved.", message: error.localizedDescription)
        }
    }

    private func removeSecrets(_ accounts: [String], reportingAs name: String? = nil) {
        for account in accounts {
            do {
                try secrets.delete(account)
            } catch where name != nil {
                variablePrompt = .notice(title: "The Keychain item for “\(name!)” could not be removed.",
                                         message: "\(error.message) It is no longer used; you can delete it in Keychain Access (service “Tavo”).")
            } catch {}
        }
        secretsChanged()
    }

    func secretsChanged() {
        secretPresence = [:]
        secretsRevision += 1
    }

    private func keychainLabel(_ name: String, scope: VariableScope, in collection: WorkspaceCollection?) -> String {
        switch scope {
        case .global: "Tavo: \(name) (global)"
        case .collection: "Tavo: \(name) (\(collection?.name ?? "collection"))"
        case .environment(let id): "Tavo: \(name) (\(collection?.name ?? "collection"), \(collection?.snapshot?.environment(id)?.document.name ?? "environment"))"
        }
    }

    // MARK: Environments

    @discardableResult
    func createEnvironment(named name: String, in collection: WorkspaceCollection, variables: [VariableBinding] = []) async -> EnvironmentEntry? {
        guard let store = collection.store else { return nil }
        do {
            let entry = try await store.saveEnvironment(EnvironmentDocument(name: name, variables: variables), allowingSensitiveValues: true)
            collection.snapshot = await store.snapshot
            selectEnvironment(entry.id, in: collection)
            return entry
        } catch {
            variablePrompt = .notice(title: "The environment could not be created.", message: error.localizedDescription)
            return nil
        }
    }

    /// Copies an environment with new ids. Secret values are copied on this Mac only when asked; those
    /// that can't be copied are listed and show as "not set".
    func duplicateEnvironment(_ entry: EnvironmentEntry, in collection: WorkspaceCollection, copySecretValues: Bool) async {
        guard let store = collection.store else { return }
        var document = entry.document
        document.id = UUID()
        document.name += " copy"
        var copied: [String] = [], notCopied: [String] = []
        for index in document.variables.indices {
            let old = document.variables[index]
            document.variables[index].id = UUID()
            guard old.isSecret, copySecretValues else { continue }
            let from = SecretStore.account(collection: collection.id, binding: old.id)
            let to = SecretStore.account(collection: collection.id, binding: document.variables[index].id)
            if case .value(let value) = secrets.lookup(from), (try? secrets.write(to, value, "Tavo: \(old.name) (\(collection.name), \(document.name))")) != nil {
                copied.append(to)
            } else {
                notCopied.append(old.name)
            }
        }
        do {
            try await store.saveEnvironment(document, allowingSensitiveValues: true)
            collection.snapshot = await store.snapshot
        } catch {
            removeSecrets(copied)
            variablePrompt = .notice(title: "The environment could not be duplicated.", message: error.localizedDescription)
            return
        }
        secretsChanged()
        if !notCopied.isEmpty {
            variablePrompt = .notice(title: "Some secret values were not copied.",
                                     message: "\(notCopied.joined(separator: ", ")) are not set in “\(document.name)” on this Mac.")
        }
    }

    func updateEnvironment(_ entry: EnvironmentEntry, in collection: WorkspaceCollection, _ change: (inout EnvironmentDocument) -> Void) async {
        guard let store = collection.store else { return }
        var document = entry.document
        change(&document)
        do {
            try await store.saveEnvironment(document, basedOn: entry.fingerprint, allowingSensitiveValues: true)
            collection.snapshot = await store.snapshot
        } catch {
            await report(error, writing: .environment(entry.id), in: collection)
        }
    }

    /// Requests of the collection that would have unresolved variables without this environment.
    func requestsAffected(byDeleting entry: EnvironmentEntry, in collection: WorkspaceCollection) -> [String] {
        guard let snapshot = collection.snapshot else { return [] }
        let without = VariableContext.assemble(collection: snapshot, environmentID: nil, overrides: collection.overrideValues, globals: globals)
        let with = VariableContext.assemble(collection: snapshot, environmentID: entry.id, overrides: collection.overrideValues, globals: globals)
        let lookup: (SecretRef) -> SecretLookup = { _ in .hidden }
        return snapshot.requests.filter { request in
            with.resolve(request.document.http, secrets: lookup).problems.count < without.resolve(request.document.http, secrets: lookup).problems.count
        }.map(\.document.name)
    }

    /// Moves the environment file to the Trash. Its Keychain values are kept, so putting the file back
    /// restores the environment completely.
    func deleteEnvironment(_ entry: EnvironmentEntry, in collection: WorkspaceCollection) async {
        guard let store = collection.store else { return }
        do {
            try await store.trashEnvironment(entry.id, basedOn: entry.fingerprint)
            collection.snapshot = await store.snapshot
            if collection.activeEnvironment == entry.id { selectEnvironment(nil, in: collection) }
        } catch {
            await report(error, writing: .environment(entry.id), in: collection)
        }
    }

    func moveEnvironment(_ entry: EnvironmentEntry, to index: Int, in collection: WorkspaceCollection) async {
        guard let store = collection.store else { return }
        do {
            try await store.moveEnvironment(entry.id, to: index)
            collection.snapshot = await store.snapshot
        } catch {
            await report(error, writing: .environment(entry.id), in: collection)
        }
    }

    // MARK: Import

    /// Adds imported variables to a scope. Every name already in the scope needs an explicit choice;
    /// rows marked secret go to the Keychain.
    @discardableResult
    func importVariables(_ rows: [ImportRow], into scope: VariableScope, in collection: WorkspaceCollection?) async -> Bool {
        let existing = bindings(scope, in: collection)
        guard let plan = ImportRow.merge(rows, into: existing) else { return false }
        guard await storeInKeychain(plan.secretIDs, in: plan.bindings, scope: scope, collection: collection) else { return false }
        // Replaced secrets that became plain values no longer need their Keychain item.
        removeSecrets(plan.unusedSecretIDs.compactMap { account(for: $0, scope: scope, in: collection) })
        return true
    }

    // MARK: Credentials in requests

    /// "Store as Secret" from the save prompt: each credential typed into a header or query parameter
    /// becomes a secret collection variable (Keychain first), the row refers to it, and the request is saved.
    @discardableResult
    func storeCredentialsAsSecrets(_ pending: PendingSave, from editor: RequestEditor) async -> SidebarItem? {
        guard let collection = collection(pending.collection), let snapshot = collection.snapshot else {
            editor.savePrompt = .failed("The collection is not available.")
            return nil
        }
        var taken = Set(snapshot.manifest.variables.map(\.name) + snapshot.environments.flatMap { $0.document.variables.map(\.name) } + globals.map(\.name))
        var document = pending.document
        var created: [VariableBinding] = []
        var replacements: [(isQuery: Bool, index: Int, original: String, replacement: String)] = []
        func convert(_ rows: inout [KeyValue], isQuery: Bool) {
            for index in rows.indices where HTTPRequest.isSensitiveName(rows[index].name) && HTTPRequest.holdsLiteralCredential(rows[index].value) {
                let original = rows[index].value
                // Keep an authorization scheme ("Bearer abc" → "Bearer {{authorization}}").
                let parts = original.split(separator: " ", maxSplits: 1)
                let hasScheme = parts.count == 2 && parts[0].count <= 12 && parts[0].allSatisfy(\.isLetter)
                let name = Self.variableName(for: rows[index].name, avoiding: taken)
                taken.insert(name)
                created.append(VariableBinding(name: name, value: .literal(hasScheme ? String(parts[1]) : original)))
                rows[index].value = (hasScheme ? "\(parts[0]) " : "") + "{{\(name)}}"
                replacements.append((isQuery, index, original, rows[index].value))
            }
        }
        convert(&document.http.headers, isQuery: false)
        convert(&document.http.query, isQuery: true)
        let variables = snapshot.manifest.variables + created
        guard await storeInKeychain(Set(created.map(\.id)), in: variables, scope: .collection, collection: collection) else { return nil }

        // The variables exist now: the draft refers to them even if saving the request fails, so a
        // retry doesn't create them again.
        for replacement in replacements {
            if replacement.isQuery {
                if editor.draft.http.query.indices.contains(replacement.index), editor.draft.http.query[replacement.index].value == replacement.original {
                    editor.draft.http.query[replacement.index].value = replacement.replacement
                }
            } else if editor.draft.http.headers.indices.contains(replacement.index), editor.draft.http.headers[replacement.index].value == replacement.original {
                editor.draft.http.headers[replacement.index].value = replacement.replacement
            }
        }
        var converted = pending
        converted.document = document
        return await commit(converted, from: editor)
    }

    /// A valid, unused variable name derived from a header or parameter name.
    static func variableName(for field: String, avoiding taken: Set<String>) -> String {
        var name = String(field.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber || "_.-".contains($0)) ? $0 : "_" })
        if !Template.isValidName(name) { name = "_" + name }
        var candidate = name, suffix = 2
        while taken.contains(candidate) {
            candidate = "\(name)_\(suffix)"
            suffix += 1
        }
        return candidate
    }
}

struct CollectionUnavailable: LocalizedError {
    var errorDescription: String? { "The collection is not available." }
}

/// One variable in the import preview, with the user's choices.
struct ImportRow: Identifiable, Hashable {
    enum Duplicate: Hashable {
        case replace
        case keepExisting
    }

    let id = UUID()
    var name: String
    var value: String
    var include = true
    var secret: Bool
    /// Required when the name already exists in the target scope.
    var duplicate: Duplicate?

    init(_ variable: ImportedVariable) {
        name = variable.name
        value = variable.value
        secret = variable.looksSecret
    }

    /// The scope's bindings after the import, the ids to store in the Keychain, and replaced secrets
    /// that became plain. `nil` while a duplicate has no choice or a name is invalid.
    static func merge(_ rows: [ImportRow], into existing: [VariableBinding]) -> (bindings: [VariableBinding], secretIDs: Set<UUID>, unusedSecretIDs: Set<UUID>)? {
        var bindings = existing
        var secretIDs = Set<UUID>(), unused = Set<UUID>()
        for row in rows where row.include {
            guard Template.isValidName(row.name) else { return nil }
            if let index = bindings.firstIndex(where: { $0.name == row.name }) {
                switch row.duplicate {
                case nil: return nil
                case .keepExisting: continue
                case .replace:
                    if bindings[index].isSecret && !row.secret { unused.insert(bindings[index].id) }
                    bindings[index].value = .literal(row.value)
                    bindings[index].enabled = true
                }
                if row.secret { secretIDs.insert(bindings[index].id) }
            } else {
                let binding = VariableBinding(name: row.name, value: .literal(row.value))
                bindings.append(binding)
                if row.secret { secretIDs.insert(binding.id) }
            }
        }
        return (bindings, secretIDs, unused)
    }

    static func needsChoice(_ row: ImportRow, existing: [VariableBinding]) -> Bool {
        row.include && existing.contains { $0.name == row.name }
    }
}
