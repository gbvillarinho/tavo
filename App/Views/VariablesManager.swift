import AppKit
import SwiftUI
import TavoKit

/// Environments and Variables, in a sheet over the window: a collection menu at the top, the
/// collection's environments and its variable scopes on the left, and the variables of the chosen scope
/// on the right. The toolbar's environment menu alone selects what is sent; while the sheet is open the
/// window behind it, toolbar included, is inactive. Edits are written when a field is submitted or loses
/// focus. Done commits the current fields and waits for pending writes before closing.
struct VariablesManager: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: VariablesManagerRequest
    /// The window's current request, whose references are marked on the rows of its own collection.
    let editor: RequestEditor?
    @State private var collectionID: UUID?
    @State private var selection: VariableScope?
    @State private var filter = ""
    @State private var addingEnvironment = false
    @State private var newEnvironmentName = ""
    @State private var renaming: EnvironmentEntry?
    @State private var renameText = ""
    @State private var deleting: EnvironmentEntry?
    @State private var importing: VariableScope?
    @State private var saves = VariableSaveQueue()
    @State private var finishing = false
    @State private var exporting: ExportRequest?

    var body: some View {
        let collections = model.collections.filter { $0.snapshot != nil }
        let collection = collectionID.flatMap(model.collection)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if collections.isEmpty {
                    Text("No collection is open. Global variables apply to every request on this Mac.")
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Collection", selection: $collectionID) {
                        ForEach(collections) { Text($0.name).tag(Optional($0.id)) }
                    }
                    .fixedSize()
                }
                Spacer()
                TextField("Filter Variables", text: $filter)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Filter Variables")
                    .frame(width: 220)
            }
            .padding(12)
            Divider()
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    scopeList(collection)
                    Divider()
                    // Below the list, as in other macOS lists: a button in a sidebar section header is
                    // out of reach of the keyboard and VoiceOver.
                    HStack {
                        Button("New Environment", systemImage: "plus", action: startNewEnvironment)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("New Environment")
                        .disabled(collection == nil)
                        Spacer()
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                }
                .frame(width: 220)
                Divider()
                if let selection, isShown(selection, in: collection) {
                    ScopeEditor(scope: selection, collection: collection, filter: filter, usage: usage(for: selection, in: collection), saves: saves,
                                environmentActions: { environmentActions($0, in: $1) }, importVariables: { importing = selection })
                } else {
                    ContentUnavailableView("Choose an Environment", systemImage: "square.stack.3d.up",
                                           description: Text("Or Collection Variables, or Global."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            Divider()
            HStack {
                Text("Changes are saved as you make them.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Done") {
                    finishing = true
                    Task {
                        let valid = saves.commitVisibleRows()
                        let saved = await saves.waitForWrites()
                        finishing = false
                        if valid && saved && model.variablePrompt == nil { dismiss() }
                    }
                }
                    .keyboardShortcut(.defaultAction)
                    .disabled(finishing)
            }
            .padding(12)
        }
        .frame(minWidth: 960, idealWidth: 960, minHeight: 560, idealHeight: 640)
        .onAppear {
            collectionID = request.collection ?? editor.flatMap { model.variableCollection(for: $0)?.id } ?? collections.first?.id
            selection = request.scope ?? defaultScope(in: collectionID.flatMap(model.collection))
        }
        .onChange(of: collectionID) { old, new in
            // Only a change made here: the first value comes with the request, and so may its scope.
            if old != nil { selection = defaultScope(in: new.flatMap(model.collection)) }
        }
        .alert("New Environment", isPresented: $addingEnvironment) {
            TextField("Environment name", text: $newEnvironmentName)
            Button("Create") {
                let name = newEnvironmentName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, let collection else { return }
                Task { if let entry = await model.createEnvironment(named: name, in: collection) { selection = .environment(entry.id) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Add an environment to \(collection?.name ?? "the collection"), such as Dev, QA, or Prod.")
        }
        .alert("Rename Environment", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { entry in
            TextField("Name", text: $renameText)
            Button("Rename") {
                let name = renameText.trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, let collection else { return }
                Task { await model.updateEnvironment(entry, in: collection) { $0.name = name } }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete “\(deleting?.document.name ?? "")”?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            presenting: deleting) { entry in
            Button("Move to Trash", role: .destructive) {
                guard let collection else { return }
                Task { await model.deleteEnvironment(entry, in: collection) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            let affected = collection.map { model.requestsAffected(byDeleting: entry, in: $0) } ?? []
            Text("The file moves to the Trash; its secret values stay in the Keychain, so restoring the file restores it completely."
                 + (affected.isEmpty ? "" : " These requests use variables only it defines and will need another environment: \(affected.joined(separator: ", ")).")
                 + " Other people get the deletion through Git like any other change.")
        }
        .sheet(item: Binding(get: { importing.map(ImportTarget.init) }, set: { importing = $0?.scope })) { target in
            if let collection { ImportVariablesSheet(collection: collection, initialScope: target.scope) }
        }
        .sheet(item: $exporting) { request in
            ExportSheet(request: request, collection: model.collection(request.collection))
        }
        // The window behind can't present while the sheet is open, so questions (such as storing a
        // credential in the Keychain) and errors about variables appear here.
        .modifier(VariablePromptPresenter())
    }

    // MARK: Scopes

    private func startNewEnvironment() {
        newEnvironmentName = ""
        addingEnvironment = true
    }

    private func scopeList(_ collection: WorkspaceCollection?) -> some View {
        List(selection: $selection) {
            if let collection {
                let environments = collection.snapshot?.environments ?? []
                Section {
                    ForEach(environments) { entry in
                        ScopeLabel(title: entry.document.name, count: entry.document.variables.count,
                                   isSelected: collection.activeEnvironment == entry.id)
                            .tag(VariableScope.environment(entry.id))
                            .contextMenu { environmentActions(entry, in: collection) }
                    }
                    .onMove { from, to in
                        guard let index = from.first else { return }
                        Task { await model.moveEnvironment(environments[index], to: to > index ? to - 1 : to, in: collection) }
                    }
                    if environments.isEmpty {
                        // The + below the list is far from an empty section, so offer the action here too.
                        Button("New Environment…", systemImage: "plus", action: startNewEnvironment)
                            .buttonStyle(.borderless)
                            .foregroundStyle(.tint)
                            .selectionDisabled()
                    }
                } header: {
                    Text("Environments")
                }
                Section("Variables") {
                    ScopeLabel(title: "Collection Variables", count: collection.snapshot?.manifest.variables.count ?? 0)
                        .tag(VariableScope.collection)
                    ScopeLabel(title: "Global", count: model.globals.count)
                        .tag(VariableScope.global)
                }
            } else {
                Section("Variables") {
                    ScopeLabel(title: "Global", count: model.globals.count)
                        .tag(VariableScope.global)
                }
            }
        }
        .listStyle(.sidebar)
        .accessibilityLabel("Scopes")
    }

    /// The menu of an environment: in its row's context menu and in the title of its variables.
    @ViewBuilder
    private func environmentActions(_ entry: EnvironmentEntry, in collection: WorkspaceCollection) -> some View {
        let environments = collection.snapshot?.environments ?? []
        Button("Import Variables…") { importing = .environment(entry.id) }
        Toggle("Confirm before sending", isOn: Binding(get: { entry.document.confirmBeforeSending }, set: { value in
            Task { await model.updateEnvironment(entry, in: collection) { $0.confirmBeforeSending = value } }
        }))
        Divider()
        Button("Rename…") { renameText = entry.document.name; renaming = entry }
        Button("Duplicate") { Task { await model.duplicateEnvironment(entry, in: collection, copySecretValues: false) } }
        Button("Duplicate with Secret Values on This Mac") { Task { await model.duplicateEnvironment(entry, in: collection, copySecretValues: true) } }
        if let index = environments.firstIndex(where: { $0.id == entry.id }) {
            Button("Move Up") { Task { await model.moveEnvironment(entry, to: index - 1, in: collection) } }.disabled(index == 0)
            Button("Move Down") { Task { await model.moveEnvironment(entry, to: index + 1, in: collection) } }.disabled(index == environments.count - 1)
        }
        Divider()
        Button("Export Environment…") { export([entry.id], of: collection) }
        if environments.count > 1 {
            Button("Export All Environments…") { export(environments.map(\.id), of: collection) }
        }
        Divider()
        Button("Delete…", role: .destructive) { deleting = entry }
    }

    /// Export reads the saved files, so edits still being written are finished first.
    private func export(_ ids: [UUID], of collection: WorkspaceCollection) {
        Task {
            let valid = saves.commitVisibleRows()
            guard await saves.waitForWrites(), valid else { return }
            exporting = ExportRequest(collection: collection.id, scope: .environments(ids))
        }
    }

    /// The selected environment when there is one, else the first, else the collection's own variables.
    private func defaultScope(in collection: WorkspaceCollection?) -> VariableScope {
        guard let collection else { return .global }
        if let active = collection.activeEnvironmentEntry { return .environment(active.id) }
        if let first = collection.snapshot?.environments.first { return .environment(first.id) }
        return .collection
    }

    private func isShown(_ scope: VariableScope, in collection: WorkspaceCollection?) -> Bool {
        switch scope {
        case .global: true
        case .collection: collection != nil
        case .environment(let id): collection?.snapshot?.environment(id) != nil
        }
    }

    /// The window's request marks rows only where it reads from: its own collection, and Global.
    private func usage(for scope: VariableScope, in collection: WorkspaceCollection?) -> RequestUsage {
        guard let editor else { return RequestUsage() }
        guard scope == .global || model.variableCollection(for: editor)?.id == collection?.id else { return RequestUsage() }
        return RequestUsage(editor: editor, model: model)
    }

    private struct ImportTarget: Identifiable {
        let scope: VariableScope
        var id: String { "\(scope)" }
    }
}

/// A scope in the list: its name and how many variables it has. The environment the toolbar selects
/// carries a check, since the toolbar can't be used while the sheet is open.
private struct ScopeLabel: View {
    let title: String
    let count: Int
    var isSelected = false

    var body: some View {
        HStack(spacing: 6) {
            Text(title).lineLimit(1)
            if isSelected {
                Image(systemName: "checkmark")
                    .font(RequestBar.secondaryFont)
                    .foregroundStyle(.secondary)
                    .help("Selected in the toolbar")
                    .accessibilityLabel("selected in the toolbar")
            }
            Spacer()
            if count > 0 {
                Text(count, format: .number)
                    .font(RequestBar.secondaryFont)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The variables of one scope: a title saying where they are used and where they are kept, the actions
/// of an environment, then Name and Value columns ending in a blank row that adds a variable.
private struct ScopeEditor<Actions: View>: View {
    let scope: VariableScope
    let collection: WorkspaceCollection?
    let filter: String
    let usage: RequestUsage
    let saves: VariableSaveQueue
    @ViewBuilder let environmentActions: (EnvironmentEntry, WorkspaceCollection) -> Actions
    let importVariables: () -> Void

    var body: some View {
        let entry: EnvironmentEntry? = if case .environment(let id) = scope { collection?.snapshot?.environment(id) } else { nil }
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title(entry))
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                    Text(subtitle(entry))
                        .font(RequestBar.secondaryFont)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if collection != nil {
                    Button("Import…", action: importVariables)
                }
                if let entry, let collection {
                    Menu("Actions for \(entry.document.name)", systemImage: "ellipsis") { environmentActions(entry, collection) }
                        .labelStyle(.iconOnly)
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help("Environment Actions")
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 10)
            if let restriction = entry?.restriction {
                Label("Read-only: \(restriction.description)", systemImage: "lock")
                    .font(RequestBar.secondaryFont)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }
            HStack(spacing: VariableRow.spacing) {
                Color.clear.frame(width: VariableRow.markWidth, height: 1)
                Text("Name").frame(maxWidth: .infinity, alignment: .leading)
                Text("Value").frame(maxWidth: .infinity, alignment: .leading)
                Color.clear.frame(width: VariableRow.controlsWidth, height: 1)
            }
            .font(RequestBar.secondaryFont)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 16)
            .padding(.bottom, 4)
            .overlay(alignment: .bottom) { Hairline() }
            .accessibilityHidden(true)
            // A stack, not a List: a table view breaks the key view loop, so Tab would skip the fields.
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ScopeRows(scope: scope, collection: collection, filter: filter, usage: usage, saves: saves)
                }
                .textFieldStyle(.plain)
                // Rows start where the column titles do.
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .id(scope)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func title(_ entry: EnvironmentEntry?) -> String {
        switch scope {
        case .environment: entry?.document.name ?? "Environment"
        case .collection: "Collection Variables"
        case .global: "Global"
        }
    }

    private func subtitle(_ entry: EnvironmentEntry?) -> String {
        switch scope {
        case .environment:
            let name = entry?.document.name ?? ""
            let when = collection?.activeEnvironment == entry?.id ? "Selected in the toolbar, so its values are sent." : "Sent when “\(name)” is selected in the toolbar."
            return when + " Kept in the collection's files."
        case .collection:
            return "Sent with every environment of “\(collection?.name ?? "")”; an environment's value wins. Kept in the collection's files."
        case .global:
            return "Sent from every collection, below its own values. Kept on this Mac only."
        }
    }
}

/// Serializes row writes so rapid edits are based on the latest saved scope, not an old snapshot.
@MainActor
final class VariableSaveQueue {
    private var rows: [UUID: () -> Bool] = [:]
    private var tail: Task<Bool, Never>?
    private var pending = 0
    private var failed = false

    func register(_ id: UUID, commit: @escaping () -> Bool) { rows[id] = commit }
    func unregister(_ id: UUID) { rows[id] = nil }

    func commitVisibleRows() -> Bool {
        rows.values.map { $0() }.allSatisfy { $0 }
    }

    func enqueue(onSkip: @escaping @MainActor () -> Void = {}, _ write: @escaping @MainActor () async -> Bool) {
        if pending == 0 { failed = false }
        let previous = tail
        pending += 1
        tail = Task {
            let canWrite = await previous?.value ?? true
            let result: Bool
            if canWrite { result = await write() }
            else { onSkip(); result = false }
            failed = failed || !result
            pending -= 1
            if pending == 0 { tail = nil }
            return result
        }
    }

    func waitForWrites() async -> Bool {
        let current = tail
        let result = await current?.value ?? !failed
        return result && !failed
    }
}

/// The rows of one scope, then a blank row: typing a valid name into it adds the variable, and a new
/// blank row appears below. The blank row keeps its identity as it becomes a variable, so its fields
/// keep focus.
private struct ScopeRows: View {
    @Environment(AppModel.self) private var model
    let scope: VariableScope
    let collection: WorkspaceCollection?
    let filter: String
    let usage: RequestUsage
    let saves: VariableSaveQueue
    @State private var blankID = UUID()

    var body: some View {
        let bindings = model.bindings(scope, in: collection)
        let shown = filter.isEmpty ? bindings : bindings.filter { $0.name.localizedCaseInsensitiveContains(filter) }
        let blank = bindings.contains { $0.id == blankID } ? [] : [VariableBinding(id: blankID, name: "", value: .literal(""))]
        ForEach(shown + blank) { binding in
            VariableRow(binding: binding, scope: scope, collection: collection,
                        isDuplicate: bindings.first { $0.name == binding.name }.map { $0.id != binding.id } ?? false,
                        isDraft: binding.id == blankID && blank.isEmpty == false, marker: usage.marker(for: binding), saves: saves)
        }
        .onChange(of: bindings) {
            if bindings.contains(where: { $0.id == blankID }) { blankID = UUID() }
        }
    }
}

// MARK: References

/// What the open request reads, so the rows it uses can be marked in place.
struct RequestUsage {
    struct Use {
        /// The binding whose value is sent, if an enabled one is visible to the request.
        var binding: UUID?
        /// Its value (masked if secret) and source, or the problem.
        var summary: String
        var isProblem: Bool
        var source: VariableSource?
    }

    /// Variables referenced directly by the request; dynamic values are not listed.
    var uses: [String: Use] = [:]
    /// References no scope defines, in request order: no row exists to mark, so they are listed on their own.
    var undefined: [String] = []

    init() {}

    init(editor: RequestEditor, model: AppModel) {
        let context = model.variableContext(for: editor)
        let secrets = model.previewLookup(for: editor)
        for name in model.preview(editor).references where uses[name] == nil && !undefined.contains(name) {
            let info = model.tokenInfo(name, in: context, secrets: secrets)
            let definitions = context.definitions(named: name)
            if definitions.isEmpty {
                if info.status == .problem { undefined.append(name) }
                continue
            }
            let effective = definitions.first(where: \.enabled)
            uses[name] = Use(binding: effective?.bindingID, summary: info.summary, isProblem: info.status == .problem, source: effective?.source)
        }
    }

    /// The mark beside a row the request reads: filled for the value that is sent, hollow for a definition
    /// that isn't (shadowed, disabled, or in an environment that isn't selected). The tooltip says which.
    struct Marker: Equatable {
        var inEffect: Bool
        var isProblem: Bool
        var help: String
    }

    func marker(for binding: VariableBinding) -> Marker? {
        guard !binding.name.isEmpty else { return nil }
        guard let use = uses[binding.name] else {
            // Only an environment that isn't selected can define a name the request can't see.
            return undefined.contains(binding.name)
                ? Marker(inEffect: false, isProblem: false, help: "Used by this request when this environment is selected") : nil
        }
        if use.binding == binding.id {
            return Marker(inEffect: true, isProblem: use.isProblem, help: use.isProblem ? use.summary : "Used by this request: \(use.summary)")
        }
        guard let source = use.source else { return Marker(inEffect: false, isProblem: use.isProblem, help: use.summary) }
        return Marker(inEffect: false, isProblem: false, help: "Used by this request, but the value sent comes from \(source.description)")
    }
}

/// One reference, in the popover of a clicked `{{name}}`: its value, editable in place when it is plain
/// text (written where it comes from: the selected environment, the collection, Global, or this Mac's
/// value), its source, what it shadows, and what to do when it can't be resolved; a secret has Reveal.
struct ReferenceDetails: View {
    @Environment(AppModel.self) private var model
    let name: String
    let editor: RequestEditor
    let session: WindowSession
    @State private var revealed: String?
    @State private var secretValue = ""
    @State private var value = ""
    /// The value being written, so submitting and then closing the popover writes it once.
    @State private var saving: String?
    @FocusState private var isEditingValue: Bool

    var body: some View {
        let collection = model.variableCollection(for: editor)
        let context = model.variableContext(for: editor)
        let info = model.tokenInfo(name, in: context, secrets: model.previewLookup(for: editor))
        let definitions = context.definitions(named: name)
        let effective = definitions.first(where: \.enabled)
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("{{\(name)}}").font(.body.monospaced().weight(.semibold))
                Spacer()
                if info.status == .problem {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).accessibilityLabel("Unresolved")
                }
            }
            if let source = model.editableSource(of: name, for: editor) {
                TextField("Value", text: $value)
                    .font(.callout.monospaced())
                    .textFieldStyle(.roundedBorder)
                    .focused($isEditingValue)
                    .onSubmit(save)
                    .onExitCommand {
                        value = model.editableSource(of: name, for: editor)?.value ?? value
                        isEditingValue = false
                    }
                    .accessibilityLabel("Value of \(name)")
                    .onAppear { value = source.value }
                    .onChange(of: source.value) { _, new in if !isEditingValue { value = new } }
                    .onChange(of: isEditingValue) { _, editing in if !editing { save() } }
                Text(effective.map { $0.source.description + ($0.isLocalOverride ? ", this Mac's value" : "") } ?? "")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text(revealed.map { "\($0) — revealed" } ?? info.summary)
                    .font(.callout.monospaced())
                    .foregroundStyle(info.status == .problem ? .red : .primary)
                    .textSelection(.enabled)
                    .lineLimit(4)
            }
            let shadowed = definitions.dropFirst(effective.flatMap { definitions.firstIndex(of: $0) }.map { $0 + 1 } ?? 0)
            if !shadowed.isEmpty {
                Text("Also defined in: " + shadowed.map { $0.source.description + ($0.enabled ? "" : " (disabled)") }.joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            actions(effective: effective, collection: collection, info: info)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func actions(effective: VariableDefinition?, collection: WorkspaceCollection?, info: TokenInfo) -> some View {
        if let effective, case .secret(let ref) = effective.value {
            let account = model.account(for: ref.binding, owner: ref.owner, in: collection)
            if case .missing = model.secretState(account) {
                HStack {
                    SecureField("Value on this Mac", text: $secretValue)
                        .onSubmit(setSecret)
                    Button("Set Value", action: setSecret).disabled(secretValue.isEmpty)
                }
            } else {
                Button(revealed == nil ? "Reveal" : "Hide") {
                    if revealed != nil { revealed = nil; return }
                    switch model.reveal(account) {
                    case .value(let value): revealed = value
                    case .unavailable(let reason): revealed = "Could not read: \(reason)"
                    default: revealed = "Not set on this Mac"
                    }
                }
                .buttonStyle(.link)
            }
        } else if effective == nil, !name.hasPrefix("$") {
            Menu("Create Variable") {
                if let collection, let environment = collection.activeEnvironmentEntry {
                    Button("In Environment “\(environment.document.name)”") { create(.environment(environment.id), collection) }
                }
                if let collection { Button("In Collection “\(collection.name)”") { create(.collection, collection) } }
                Button("Global") { create(.global, collection) }
            }
            .fixedSize()
        }
        if info.status != .problem || effective != nil {
            Button("Manage Variables…") { session.showVariables(collection: collection?.id, scope: scope(of: effective, in: collection)) }
                .buttonStyle(.link)
        }
    }

    private func save() {
        guard let source = model.editableSource(of: name, for: editor), value != source.value, value != saving else { return }
        let collection = model.variableCollection(for: editor)
        let value = value
        saving = value
        Task {
            await model.setValue(value, of: source, in: collection)
            saving = nil
        }
    }

    private func scope(of definition: VariableDefinition?, in collection: WorkspaceCollection?) -> VariableScope? {
        switch definition?.source {
        case .global: .global
        case .collection: .collection
        case .environment: collection?.activeEnvironment.map { .environment($0) }
        case .temporary, nil: nil
        }
    }

    private func setSecret() {
        let collection = model.variableCollection(for: editor)
        guard !secretValue.isEmpty, let definition = model.variableContext(for: editor).definitions(named: name).first(where: \.enabled),
              case .secret(let ref) = definition.value else { return }
        let scope: VariableScope
        switch definition.source {
        case .global: scope = .global
        case .collection: scope = .collection
        case .environment: scope = .environment(collection?.activeEnvironment ?? UUID())
        case .temporary: return
        }
        let binding = VariableBinding(id: ref.binding, name: name, value: .secret)
        model.setSecretValue(secretValue, for: binding, scope: scope, in: collection)
        secretValue = ""
    }

    private func create(_ scope: VariableScope, _ collection: WorkspaceCollection?) {
        Task {
            // The popover then shows the new variable's value field.
            await model.createVariable(named: name, value: "", secret: HTTPRequest.isSensitiveName(name), scope: scope, in: collection)
        }
    }
}

// MARK: Environments

/// "No Environment" and the collection's environments; one click selects for every window.
struct EnvironmentPicker: View {
    @Environment(AppModel.self) private var model
    let collection: WorkspaceCollection

    var body: some View {
        Picker("Environment", selection: Binding(get: { collection.activeEnvironment }, set: { model.selectEnvironment($0, in: collection) })) {
            Text("No Environment").tag(UUID?.none)
            ForEach(collection.snapshot?.environments ?? []) { entry in
                Text(entry.document.name + (entry.document.confirmBeforeSending ? " (asks before sending)" : "")).tag(Optional(entry.id))
            }
            if let missing = collection.activeEnvironment, collection.activeEnvironmentEntry == nil {
                Text("Missing environment").tag(Optional(missing))
            }
        }
    }
}

// MARK: Bindings

private struct VariableRow: View {
    @Environment(AppModel.self) private var model
    let binding: VariableBinding
    let scope: VariableScope
    let collection: WorkspaceCollection?
    let isDuplicate: Bool
    /// The blank row at the end of a scope: it becomes a variable once its name is valid.
    let isDraft: Bool
    let marker: RequestUsage.Marker?
    let saves: VariableSaveQueue

    @State private var name = ""
    @State private var value = ""
    @State private var detail = ""
    @State private var localValue = ""
    @State private var secretValue = ""
    @State private var revealed: String?
    @State private var confirmingPlain = false
    @State private var confirmingDelete = false
    @State private var showingDetails = false
    @State private var validationRequested = false
    @State private var hovering = false
    /// The version of this row being written, so the same edit isn't written twice.
    @State private var saving: VariableBinding?
    @FocusState private var focus: Field?

    enum Field { case name, value, detail, local, secret, menu, delete }

    /// Shared with the column titles above the rows.
    static let spacing: CGFloat = 6
    static let markWidth: CGFloat = 8
    static let controlsWidth: CGFloat = 44

    var body: some View {
        // The menu and delete button appear on hover, or while anything in the row has keyboard focus, so
        // Tab reaches them; they stay in the layout so the row doesn't shift when they appear. The blank
        // row has neither until it is a variable.
        let showsControls = !isDraft && (hovering || focus != nil)
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: Self.spacing) {
                usageMark
                TextField("Name", text: $name)
                    .font(.body.monospaced()).focused($focus, equals: .name)
                    .onSubmit(commit)
                    .accessibilityLabel(isDraft ? "New variable name" : binding.enabled ? "Variable name" : "Variable name, disabled")
                if binding.isSecret {
                    secretField
                } else {
                    TextField("Value", text: $value)
                        .font(.body.monospaced()).focused($focus, equals: .value)
                        .onSubmit(commit)
                        .accessibilityLabel(isDraft ? "New variable value" : "Value of \(name)")
                }
                HStack(spacing: 4) {
                Menu("Actions for \(name.isEmpty ? "Variable" : name)", systemImage: "ellipsis") { rowActions }
                    .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .focused($focus, equals: .menu)
                    .help("Variable Actions")
                    .opacity(showsControls ? 1 : 0)
                Button("Delete Variable", systemImage: "trash") { requestDelete() }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                    .focused($focus, equals: .delete)
                    .help("Delete Variable")
                    .opacity(showsControls ? 1 : 0)
                }
                .frame(width: Self.controlsWidth, alignment: .trailing)
                .disabled(isDraft)
                .accessibilityHidden(isDraft)
            }
            if validationRequested && !Template.isValidName(name) {
                Text("Names start with a letter or _, then letters, digits, _, . or -.").font(.caption).foregroundStyle(.red)
            } else if isDuplicate {
                Text("Another variable here has this name; the first one is used.").font(.caption).foregroundStyle(.orange)
            }
            if collection?.overrides[binding.id.uuidString] != nil {
                Text("Using this Mac's value.").font(.caption).foregroundStyle(.secondary)
            }
            if binding.isSecret, case .unavailable(let reason) = model.secretState(model.account(for: binding.id, scope: scope, in: collection)) {
                Text(reason).font(.caption).foregroundStyle(.red)
            }
            if let revealed { Text(revealed).font(.callout.monospaced()).textSelection(.enabled) }
        }
        .onHover { hovering = $0 }
        .contextMenu { rowActions }
        .accessibilityElement(children: .contain)
        .accessibilityActions {
            if !isDraft { Button(binding.enabled ? "Disable Variable" : "Enable Variable") { setEnabled(!binding.enabled) } }
            Button("Delete Variable") { requestDelete() }
        }
        .popover(isPresented: $showingDetails) {
            VStack(alignment: .leading) {
                Text("Variable Details").font(.headline)
                TextField("Description", text: $detail).focused($focus, equals: .detail).onSubmit(commit)
                if scope != .global, !binding.isSecret, collection != nil {
                    TextField("Value on this Mac only", text: $localValue).focused($focus, equals: .local).onSubmit(commitLocal)
                    Text("Overrides the shared value on this Mac.").font(.caption).foregroundStyle(.secondary)
                }
                if binding.isSecret {
                    Button(revealed == nil ? "Reveal Secret" : "Hide Secret") { toggleReveal() }
                }
            }.padding().frame(width: 300)
        }
        // A disabled variable is dimmed and ignored when sending; Enable is in its menu.
        .opacity(binding.enabled ? 1 : 0.45)
        .onAppear {
            load()
            registerSave()
        }
        .onDisappear { saves.unregister(binding.id) }
        .onChange(of: binding) { if focus == nil { load() }; registerSave() }
        .onChange(of: isDraft) { registerSave() }
        .onChange(of: focus) { old, new in
            guard old != new else { return }
            switch old {
            case .local: commitLocal()
            case .secret: setSecret()
            case .name, .value, .detail: commit()
            case .menu, .delete, nil: break
            }
        }
        .confirmationDialog("Delete “\(binding.name)”?", isPresented: $confirmingDelete) {
            Button("Delete Variable", role: .destructive) { Task { await model.deleteBinding(binding, scope: scope, in: collection) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This also removes its value on this Mac.") }
        .confirmationDialog("Store “\(binding.name)” as plain text?", isPresented: $confirmingPlain) {
            Button("Store as Plain Text", role: .destructive) { Task { await model.makePlain(binding, scope: scope, in: collection) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(scope == .global ? "The value moves from the Keychain to Tavo's local settings file on this Mac." : "The value moves from the Keychain into the collection files, which are plain text and often shared through Git.")
        }
    }

    /// Shared by the row's menu and its context menu.
    @ViewBuilder
    private var rowActions: some View {
        if !isDraft {
            Button(binding.enabled ? "Disable Variable" : "Enable Variable") { setEnabled(!binding.enabled) }
            Button("Variable Details…") { showingDetails = true }
            Toggle("Secret (Keychain)", isOn: Binding(get: { binding.isSecret }, set: { secret in
                if secret {
                    Task { await model.storeInKeychain([binding.id], in: model.bindings(scope, in: collection), scope: scope, collection: collection) }
                } else { confirmingPlain = true }
            }))
            Divider()
        }
        Button("Delete Variable", role: .destructive) { requestDelete() }
    }

    /// A fixed-width slot, so names line up whether or not the row is marked.
    private var usageMark: some View {
        Image(systemName: marker?.inEffect == true ? "circle.fill" : "circle")
            .font(.system(size: 6, weight: .semibold))
            .foregroundStyle(marker?.isProblem == true ? AnyShapeStyle(.red) : marker?.inEffect == true ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            .frame(width: 8)
            .opacity(marker == nil ? 0 : 1)
            .help(marker?.help ?? "")
            .accessibilityLabel(marker?.help ?? "")
            .accessibilityHidden(marker == nil)
    }

    private func setEnabled(_ enabled: Bool) {
        update { $0.enabled = enabled }
    }

    private var secretField: some View {
        let state = model.secretState(model.account(for: binding.id, scope: scope, in: collection))
        return SecureField(state == .hidden ? "Stored in Keychain" : "Not set on this Mac", text: $secretValue)
            .focused($focus, equals: .secret).onSubmit(setSecret)
            .accessibilityLabel("Secret value of \(name)")
            .help(state == .hidden ? "Type to replace the secret" : "Set the secret on this Mac")
    }

    private func toggleReveal() {
        if revealed != nil { revealed = nil; return }
        switch model.reveal(model.account(for: binding.id, scope: scope, in: collection)) {
        case .value(let value): revealed = value
        case .unavailable(let reason): revealed = "Could not read: \(reason)"
        default: revealed = "Not set on this Mac"
        }
    }

    private func requestDelete() {
        if isDraft { name = ""; value = ""; validationRequested = false } else { confirmingDelete = true }
    }

    private func registerSave() {
        saves.register(binding.id) {
            if isDraft && name.isEmpty && value.isEmpty && detail.isEmpty && secretValue.isEmpty { return true }
            guard Template.isValidName(name) else { validationRequested = true; return false }
            commit()
            commitLocal()
            setSecret()
            return true
        }
    }

    private func load() {
        name = binding.name
        value = binding.literal ?? ""
        detail = binding.description
        localValue = collection?.overrides[binding.id.uuidString] ?? ""
    }

    private func commit() {
        guard Template.isValidName(name) else { validationRequested = !name.isEmpty; return }
        update { updated in
            updated.name = name
            updated.description = detail
            if !updated.isSecret { updated.value = .literal(value) }
        }
    }

    private func update(_ change: (inout VariableBinding) -> Void) {
        let bindings = model.bindings(scope, in: collection)
        let updated: VariableBinding
        let original: VariableBinding
        if let index = bindings.firstIndex(where: { $0.id == binding.id }) {
            original = saving ?? bindings[index]
            var next = original
            change(&next)
            guard next != original else { return }
            updated = next
        } else if isDraft {
            original = saving ?? binding
            var new = original
            change(&new)
            guard Template.isValidName(new.name) else { return }
            guard new != original else { return }
            updated = new
        } else { return }
        // Return in a list both submits the field and ends editing. The second commit comes before the
        // first write lands, so it would write the same edit again from the version on disk before it,
        // which is refused as a change made outside Tavo (or, for the blank row, adds it twice).
        guard updated != saving else { return }
        saving = updated
        saves.enqueue(onSkip: { if saving == updated { saving = nil } }) {
            var latest = model.bindings(scope, in: collection)
            if let index = latest.firstIndex(where: { $0.id == updated.id }) {
                let before = latest[index]
                if original.name != updated.name { latest[index].name = updated.name }
                if original.value != updated.value { latest[index].value = updated.value }
                if original.description != updated.description { latest[index].description = updated.description }
                if original.enabled != updated.enabled { latest[index].enabled = updated.enabled }
                if latest[index] == before { if saving == updated { saving = nil }; return true }
            } else if isDraft {
                latest.append(updated)
            } else {
                if saving == updated { saving = nil }
                return false
            }
            let result = await model.saveBindings(latest, scope: scope, in: collection)
            if saving == updated { saving = nil }
            return result
        }
    }

    private func commitLocal() {
        guard let collection else { return }
        let current = collection.overrides[binding.id.uuidString] ?? ""
        guard localValue != current else { return }
        model.setOverride(localValue.isEmpty ? nil : localValue, for: binding, in: collection)
    }

    private func setSecret() {
        guard !secretValue.isEmpty else { return }
        model.setSecretValue(secretValue, for: binding, scope: scope, in: collection)
        secretValue = ""
        revealed = nil
    }
}

// MARK: Sheets

/// "Create Variable from Selection…": name it, choose where it lives; the selection becomes a reference.
struct CreateVariableSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let value: String
    let editor: RequestEditor
    let onCreated: (String) -> Void
    @State private var name = ""
    @State private var scope = VariableScope.global
    @State private var secret = false

    var body: some View {
        let collection = model.variableCollection(for: editor)
        let taken = model.bindings(scope, in: collection).contains { $0.name == name }
        Form {
            TextField("Name", text: $name)
            Picker("Defined in", selection: $scope) {
                if let collection, let environment = collection.activeEnvironmentEntry {
                    Text("Environment “\(environment.document.name)”").tag(VariableScope.environment(environment.id))
                }
                if let collection { Text("Collection “\(collection.name)”").tag(VariableScope.collection) }
                Text("Global (this Mac)").tag(VariableScope.global)
            }
            Toggle("Secret (stored in the Keychain)", isOn: $secret)
            LabeledContent("Value", value: secret ? VariableContext.mask : value)
            if !name.isEmpty && !Template.isValidName(name) {
                Text("Names start with a letter or _, then letters, digits, _, . or -.").foregroundStyle(.red)
            } else if taken {
                Text("A variable with this name already exists there.").foregroundStyle(.red)
            }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Create") {
                    Task {
                        if await model.createVariable(named: name, value: value, secret: secret, scope: scope, in: collection) {
                            onCreated(name)
                        }
                        dismiss()
                    }
                }
                .disabled(!Template.isValidName(name) || taken)
            }
        }
        .onAppear {
            if let collection {
                scope = collection.activeEnvironmentEntry.map { .environment($0.id) } ?? .collection
            }
        }
        .onChange(of: name) { secret = secret || HTTPRequest.isSensitiveName(name) }
    }
}

/// Import from a `.env` file or a flat JSON object: preview, choose secrets, decide every duplicate.
struct ImportVariablesSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let collection: WorkspaceCollection
    /// Where the variables go unless the user picks another; nil: the selected environment.
    var initialScope: VariableScope? = nil
    @State private var text = ""
    @State private var rows: [ImportRow] = []
    @State private var problem: String?
    @State private var target = Target.newEnvironment
    @State private var environmentName = "Imported"

    enum Target: Hashable {
        case environment(UUID)
        case newEnvironment
        case collection
        case global
    }

    var body: some View {
        let existing = existingBindings
        Form {
            Section {
                HStack {
                    Button("Choose File…", action: chooseFile)
                    Text("or paste .env or JSON text:").foregroundStyle(.secondary)
                }
                TextEditor(text: $text)
                    .font(.body.monospaced())
                    .frame(height: 90)
                    .accessibilityLabel("Text to import")
                if let problem { Text(problem).foregroundStyle(.red) }
            }
            Section {
                Picker("Import into", selection: $target) {
                    Text("New environment").tag(Target.newEnvironment)
                    ForEach(collection.snapshot?.environments ?? []) { Text("Environment “\($0.document.name)”").tag(Target.environment($0.id)) }
                    Text("Collection “\(collection.name)”").tag(Target.collection)
                    Text("Global (this Mac)").tag(Target.global)
                }
                if target == .newEnvironment {
                    TextField("Environment name", text: $environmentName)
                }
            }
            Section("Variables") {
                if rows.isEmpty { Text("Nothing to import yet.").foregroundStyle(.secondary) }
                ForEach($rows) { $row in
                    HStack {
                        Toggle("Import \(row.name)", isOn: $row.include).labelsHidden()
                        Text(row.name).font(.body.monospaced())
                        Text(row.secret ? VariableContext.mask : row.value).font(.body.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                        Spacer()
                        Toggle("Secret", isOn: $row.secret).toggleStyle(.checkbox)
                        if ImportRow.needsChoice(row, existing: existing) {
                            Picker("Already exists", selection: $row.duplicate) {
                                Text("Choose…").tag(ImportRow.Duplicate?.none)
                                Text("Replace").tag(ImportRow.Duplicate?.some(.replace))
                                Text("Keep Existing").tag(ImportRow.Duplicate?.some(.keepExisting))
                            }
                            .fixedSize()
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 560, height: 520)
        .onChange(of: text) { parse() }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Import") { Task { await apply() } }
                    .disabled(rows.isEmpty || ImportRow.merge(rows, into: existing) == nil
                              || (target == .newEnvironment && environmentName.trimmingCharacters(in: .whitespaces).isEmpty))
            }
        }
        .onAppear {
            switch initialScope {
            case .environment(let id): target = .environment(id)
            case .collection: target = .collection
            case .global: target = .global
            case nil: if let active = collection.activeEnvironmentEntry { target = .environment(active.id) }
            }
        }
    }

    private var existingBindings: [VariableBinding] {
        switch target {
        case .newEnvironment: []
        case .environment(let id): model.bindings(.environment(id), in: collection)
        case .collection: model.bindings(.collection, in: collection)
        case .global: model.globals
        }
    }

    private func parse() {
        do {
            rows = try VariableImport.parse(text).map(ImportRow.init)
            problem = nil
        } catch {
            rows = []
            problem = text.isEmpty ? nil : error.message
        }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose a .env file or a JSON file with name/value pairs."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= 1 << 20 else { problem = "The file is larger than 1 MB."; return }
            text = try String(contentsOf: url, encoding: .utf8)
        } catch {
            problem = "The file could not be read as UTF-8 text: \(error.localizedDescription)"
        }
    }

    private func apply() async {
        let scope: VariableScope
        switch target {
        case .environment(let id): scope = .environment(id)
        case .collection: scope = .collection
        case .global: scope = .global
        case .newEnvironment:
            guard let entry = await model.createEnvironment(named: environmentName.trimmingCharacters(in: .whitespaces), in: collection) else { return }
            scope = .environment(entry.id)
        }
        if await model.importVariables(rows, into: scope, in: collection) { dismiss() }
    }
}

/// The toolbar's environment menu: the selected environment is always visible in its label.
struct EnvironmentMenu: View {
    @Environment(AppModel.self) private var model
    let editor: RequestEditor?
    let session: WindowSession

    var body: some View {
        let collection = editor.flatMap(model.variableCollection(for:))
        Menu {
            if let collection {
                EnvironmentPicker(collection: collection)
                    .pickerStyle(.inline)
                Divider()
                Button("Manage Environments…") { session.showVariables(collection: collection.id) }
            }
            if let editor, editor.isScratch {
                // Inline under a section title, not a submenu: a submenu as the only item made the pointer
                // travel into it, and near the screen edge it opened back over the menu.
                Section("Use Variables From") {
                    Picker("Use Variables From", selection: Binding(get: { editor.variableCollection }, set: { editor.variableCollection = $0 })) {
                        Text("No Collection").tag(UUID?.none)
                        ForEach(model.collections.filter { $0.snapshot != nil }) { Text($0.name).tag(Optional($0.id)) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
            }
        } label: {
            Label(label(collection), systemImage: "square.stack.3d.up")
                .labelStyle(.titleAndIcon)
        }
        .help("Environment for this collection, in every window")
        .accessibilityLabel("Environment: \(label(collection))")
        .disabled(editor == nil)
    }

    private func label(_ collection: WorkspaceCollection?) -> String {
        guard let collection else { return "No Environment" }
        if let entry = collection.activeEnvironmentEntry { return entry.document.name }
        return collection.activeEnvironment == nil ? "No Environment" : "Missing Environment"
    }
}
