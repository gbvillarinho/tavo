import AppKit
import SwiftUI
import TavoKit

/// The Variables inspector: the editable variables of the selected environment, the collection's other
/// environments (collapsed), the collection and the global scope. Rows the open request reads are marked;
/// references that nothing defines are listed above them. The toolbar alone says which environment is
/// selected. Edits are written when a field is submitted or loses focus, one file write per edit.
struct VariablesInspector: View {
    @Environment(AppModel.self) private var model
    let editor: RequestEditor?
    let session: WindowSession
    @State private var filter = ""
    @State private var addingEnvironment = false
    @State private var environmentName = ""
    @State private var showsOtherEnvironments = false

    var body: some View {
        let collection = editor.flatMap(model.variableCollection(for:))
        let usage = editor.map { RequestUsage(editor: $0, model: model) } ?? RequestUsage()
        List {
            TextField("Filter Variables", text: $filter)
                .textFieldStyle(.roundedBorder)
            if let editor {
                UndefinedReferencesSection(editor: editor, session: session, usage: usage,
                                           showHint: model.bindings(.global, in: collection).isEmpty && (collection.map { model.bindings(.collection, in: $0).isEmpty && ($0.snapshot?.environments.allSatisfy { $0.document.variables.isEmpty } ?? true) } ?? true))
            }
            if let collection {
                Section {
                    HStack {
                        Label(collection.name, systemImage: "folder")
                            .font(.headline)
                            .lineLimit(1)
                            .accessibilityLabel("Collection: \(collection.name)")
                        Button("Add Environment to \(collection.name)", systemImage: "plus") {
                            environmentName = ""
                            addingEnvironment = true
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.primary)
                        .help("Add Environment to \(collection.name)")
                        Spacer()
                    }
                } header: {
                    Text("Collection")
                }
                if collection.activeEnvironment != nil && collection.activeEnvironmentEntry == nil {
                    Label("The selected environment no longer exists. Choose another in the toolbar before sending.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                }
                let environments = collection.snapshot?.environments ?? []
                let others = environments.filter { $0.id != collection.activeEnvironmentEntry?.id }
                if let active = collection.activeEnvironmentEntry {
                    EnvironmentSection(collection: collection, environment: active, filter: filter, usage: usage, indent: 12)
                }
                if !others.isEmpty {
                    // One collapsed line instead of a section per environment: only the selected one is sent.
                    // A filter shows every match, so it opens the line.
                    let open = showsOtherEnvironments || !filter.isEmpty
                    let title = collection.activeEnvironmentEntry == nil ? "Environments" : "Other Environments"
                    Section {
                    } header: {
                        DisclosureHeader(title: open ? title : "\(title): " + others.map(\.document.name).joined(separator: ", "),
                                         isExpanded: Binding(get: { open }, set: { showsOtherEnvironments = $0 }),
                                         canToggle: filter.isEmpty) {}
                            .padding(.leading, 12)
                    }
                    if open {
                        ForEach(others) { environment in
                            EnvironmentSection(collection: collection, environment: environment, filter: filter, usage: usage, indent: 24)
                        }
                    }
                }
                if environments.isEmpty {
                    Text("Add an environment to define values for Dev, QA, or Prod.")
                        .foregroundStyle(.secondary)
                        .padding(.leading, 12)
                }
                VariablesSection(title: "Collection Variables", addLabel: "Add variable to Collection Variables", scope: .collection,
                                 collection: collection, filter: filter, usage: usage, indent: 12)
            } else if let editor, editor.isScratch {
                Section("Collection") {
                    Text("Choose a collection in the environment menu to use its variables.")
                        .foregroundStyle(.secondary)
                }
            }
            VariablesSection(title: "Global", addLabel: "Add global variable", scope: .global, collection: collection,
                             filter: filter, usage: usage, startsExpanded: false)
        }
        .listStyle(.sidebar)
        .alert("Add Environment to \(collection?.name ?? "Collection")", isPresented: $addingEnvironment) {
            TextField("Environment name", text: $environmentName)
            Button("Create") {
                let name = environmentName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, let collection else { return }
                Task { await model.createEnvironment(named: name, in: collection) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Create an environment for this collection, such as Dev, QA, or Prod.")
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

/// References the request makes that no scope defines (or invalid dynamic values), with Create Variable.
/// Everything that is defined is marked on its row instead.
private struct UndefinedReferencesSection: View {
    let editor: RequestEditor
    let session: WindowSession
    let usage: RequestUsage
    let showHint: Bool

    var body: some View {
        if !usage.undefined.isEmpty {
            Section("Not Defined") {
                ForEach(usage.undefined, id: \.self) { name in
                    ReferenceDetails(name: name, editor: editor, session: session, showsEditLink: false)
                }
            }
        } else if showHint && usage.uses.isEmpty {
            Text("Use {{ in a request field to insert a variable.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// One reference: its value (masked if secret, with Reveal), its source, what it shadows, and what to
/// do when it can't be resolved. Shown in the inspector and in the popover of a clicked reference.
struct ReferenceDetails: View {
    @Environment(AppModel.self) private var model
    let name: String
    let editor: RequestEditor
    let session: WindowSession
    /// Off inside the inspector itself, where the link would lead nowhere.
    var showsEditLink = true
    @State private var revealed: String?
    @State private var secretValue = ""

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
            Text(revealed.map { "\($0) — revealed" } ?? info.summary)
                .font(.callout.monospaced())
                .foregroundStyle(info.status == .problem ? .red : .primary)
                .textSelection(.enabled)
                .lineLimit(4)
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
        if showsEditLink && (info.status != .problem || effective != nil) {
            Button("Edit in Variables") { session.showsInspector = true }
                .buttonStyle(.link)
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
            await model.createVariable(named: name, value: "", secret: HTTPRequest.isSensitiveName(name), scope: scope, in: collection)
            session.showsInspector = true
        }
    }
}

// MARK: Environments

private struct EnvironmentSection: View {
    @Environment(AppModel.self) private var model
    let collection: WorkspaceCollection
    let environment: EnvironmentEntry
    let filter: String
    let usage: RequestUsage
    let indent: CGFloat
    @State private var renaming = false
    @State private var name = ""
    @State private var deleting = false
    @State private var importing = false

    var body: some View {
        let environments = collection.snapshot?.environments ?? []
        let isActive = collection.activeEnvironment == environment.id
        VariablesSection(title: environment.document.name,
                         accessibilityTitle: "Environment \(environment.document.name)" + (isActive ? ", selected" : ""),
                         addLabel: "Add variable to environment \(environment.document.name)",
                         scope: .environment(environment.id), collection: collection, filter: filter, usage: usage, indent: indent,
                         notice: environment.restriction.map { "Read-only: \($0.description)" }) {
                Menu("Actions for \(environment.document.name)", systemImage: "ellipsis") {
                    Button("Import Variables…") { importing = true }
                    Toggle("Confirm before sending", isOn: Binding(get: { environment.document.confirmBeforeSending }, set: { value in
                        Task { await model.updateEnvironment(environment, in: collection) { $0.confirmBeforeSending = value } }
                    }))
                    Divider()
                    Button("Rename “\(environment.document.name)”…") { name = environment.document.name; renaming = true }
                    Button("Duplicate") { Task { await model.duplicateEnvironment(environment, in: collection, copySecretValues: false) } }
                    Button("Duplicate with Secret Values on This Mac") { Task { await model.duplicateEnvironment(environment, in: collection, copySecretValues: true) } }
                    if let index = environments.firstIndex(where: { $0.id == environment.id }) {
                        Button("Move Up") { Task { await model.moveEnvironment(environment, to: index - 1, in: collection) } }.disabled(index == 0)
                        Button("Move Down") { Task { await model.moveEnvironment(environment, to: index + 1, in: collection) } }.disabled(index == environments.count - 1)
                    }
                    Divider()
                    Button("Delete “\(environment.document.name)”…", role: .destructive) { deleting = true }
                }
                .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("Environment Actions")
        }
        .alert("Rename Environment", isPresented: $renaming) {
            TextField("Name", text: $name)
            Button("Rename") {
                let trimmed = name.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { return }
                Task { await model.updateEnvironment(environment, in: collection) { $0.name = trimmed } }
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete “\(environment.document.name)”?", isPresented: $deleting) {
            Button("Move to Trash", role: .destructive) { Task { await model.deleteEnvironment(environment, in: collection) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            let affected = model.requestsAffected(byDeleting: environment, in: collection)
            Text("The file moves to the Trash; its secret values stay in the Keychain, so restoring the file restores it completely."
                 + (affected.isEmpty ? "" : " These requests use variables only it defines and will need another environment: \(affected.joined(separator: ", ")).")
                 + " Other people get the deletion through Git like any other change.")
        }
        .sheet(isPresented: $importing) {
            ImportVariablesSheet(collection: collection, initialEnvironment: environment.id)
        }
    }
}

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

/// The title of every variables section: a disclosure button with the name, then the section's actions.
private struct DisclosureHeader<Actions: View>: View {
    let title: String
    var accessibilityTitle: String?
    @Binding var isExpanded: Bool
    /// Off while a draft row is open, so collapsing can't hide it, and while a filter forces sections open.
    var canToggle = true
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(spacing: 6) {
            Button {
                isExpanded.toggle()
            } label: {
                Label(title, systemImage: isExpanded ? "chevron.down" : "chevron.right")
                    .lineLimit(1)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(accessibilityTitle ?? title)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .disabled(!canToggle)
            Spacer()
            actions
        }
        // Section headers extend further right than rows; this puts ⋯ and + above the rows' ⋯ and delete.
        .padding(.trailing, 15)
    }
}

/// The variables of one scope under a collapsible title, with a small Add Variable button in it.
private struct VariablesSection<Actions: View>: View {
    let title: String
    let accessibilityTitle: String?
    let addLabel: String
    let scope: VariableScope
    let collection: WorkspaceCollection?
    let filter: String
    let usage: RequestUsage
    let indent: CGFloat
    let notice: String?
    let actions: Actions
    @State private var expanded: Bool
    @State private var draftID: UUID?

    init(title: String, accessibilityTitle: String? = nil, addLabel: String, scope: VariableScope, collection: WorkspaceCollection?,
         filter: String, usage: RequestUsage, indent: CGFloat = 0, notice: String? = nil, startsExpanded: Bool = true,
         @ViewBuilder actions: () -> Actions = { EmptyView() }) {
        self.title = title
        self.accessibilityTitle = accessibilityTitle
        self.addLabel = addLabel
        self.scope = scope
        self.collection = collection
        self.filter = filter
        self.usage = usage
        self.indent = indent
        self.notice = notice
        self.actions = actions()
        _expanded = State(initialValue: startsExpanded)
    }

    var body: some View {
        // A filter shows every match, so it opens collapsed sections.
        let open = expanded || !filter.isEmpty
        Section {
            if open {
                Group {
                    if let notice { Label(notice, systemImage: "lock").foregroundStyle(.secondary) }
                    BindingRows(scope: scope, collection: collection, filter: filter, usage: usage, draftID: $draftID)
                }
                .padding(.leading, indent)
            }
        } header: {
            DisclosureHeader(title: title, accessibilityTitle: accessibilityTitle, isExpanded: Binding(get: { open }, set: { expanded = $0 }),
                             canToggle: draftID == nil && filter.isEmpty) {
                actions
                Button("Add Variable", systemImage: "plus") {
                    expanded = true
                    draftID = UUID()
                }
                .labelStyle(.iconOnly).buttonStyle(.borderless)
                .accessibilityLabel(addLabel)
                .disabled(draftID != nil)
                .help("Add Variable")
            }
            .padding(.leading, indent)
        }
    }
}

private struct BindingRows: View {
    @Environment(AppModel.self) private var model
    let scope: VariableScope
    let collection: WorkspaceCollection?
    let filter: String
    let usage: RequestUsage
    @Binding var draftID: UUID?

    var body: some View {
        let bindings = model.bindings(scope, in: collection)
        let shown = filter.isEmpty ? bindings : bindings.filter { $0.name.localizedCaseInsensitiveContains(filter) || $0.id == draftID }
        let draft = draftID.flatMap { id in bindings.contains(where: { $0.id == id }) ? nil : VariableBinding(id: id, name: "", value: .literal("")) }
        if bindings.isEmpty && draft == nil {
            Text("No Variables")
                .font(.caption).foregroundStyle(.secondary)
                .padding(.leading, 14) // under the names, past the rows' usage mark

        }
        ForEach(shown + (draft.map { [$0] } ?? [])) { binding in
            VariableRow(binding: binding, scope: scope, collection: collection,
                        isDuplicate: bindings.contains(where: { $0.id == binding.id }) && bindings.first { $0.name == binding.name }?.id != binding.id,
                        isDraft: draft?.id == binding.id, marker: usage.marker(for: binding),
                        discardDraft: { draftID = nil })
        }
        .onChange(of: bindings) {
            if let id = draftID, bindings.contains(where: { $0.id == id }) { draftID = nil }
        }
    }
}

private struct VariableRow: View {
    @Environment(AppModel.self) private var model
    let binding: VariableBinding
    let scope: VariableScope
    let collection: WorkspaceCollection?
    let isDuplicate: Bool
    let isDraft: Bool
    let marker: RequestUsage.Marker?
    let discardDraft: () -> Void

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
    @FocusState private var focus: Field?

    enum Field { case name, value, detail, local, secret, menu, delete }

    var body: some View {
        // The menu and delete button appear on hover, or while anything in the row has keyboard focus, so
        // Tab reaches them; they stay in the layout so the row doesn't shift when they appear.
        let showsControls = hovering || focus != nil
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                usageMark
                TextField("VARIABLE_NAME", text: $name)
                    .font(.body.monospaced()).focused($focus, equals: .name)
                    .onSubmit(commit).accessibilityLabel(binding.enabled ? "Variable name" : "Variable name, disabled")
                if binding.isSecret {
                    secretField
                } else {
                    TextField("value", text: $value)
                        .font(.body.monospaced()).focused($focus, equals: .value)
                        .onSubmit(commit).accessibilityLabel("Value of \(name)")
                }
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
        .onAppear { load(); if isDraft { focus = .name } }
        .onChange(of: binding) { if focus == nil { load() } }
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
        if isDraft { discardDraft() } else { confirmingDelete = true }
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
        var bindings = model.bindings(scope, in: collection)
        if let index = bindings.firstIndex(where: { $0.id == binding.id }) {
            let before = bindings[index]
            change(&bindings[index])
            guard bindings[index] != before else { return }
        } else if isDraft {
            var new = binding
            change(&new)
            guard Template.isValidName(new.name) else { return }
            bindings.append(new)
        } else { return }
        Task { await model.saveBindings(bindings, scope: scope, in: collection) }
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
    var initialEnvironment: UUID? = nil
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
            if let initialEnvironment { target = .environment(initialEnvironment) }
            else if let active = collection.activeEnvironmentEntry { target = .environment(active.id) }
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
                Button("Manage Environments…") { session.showsInspector = true }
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
