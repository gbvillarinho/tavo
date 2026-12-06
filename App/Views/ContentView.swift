import SwiftUI
import TavoKit

/// One window. Temporary native layout (sidebar, tabs, editor, response; variables in a sheet) until the
/// owner's designs arrive. It waits for the workspace and last session to be restored, then takes over
/// one of the last session's windows or starts with a scratch request.
struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let windowID: UUID
    @State private var session: WindowSession?

    var body: some View {
        @Bindable var model = model
        Group {
            if let session {
                WindowContent(session: session)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: model.isRestored) {
            guard model.isRestored, session == nil else { return }
            session = model.session(for: windowID)
            for id in model.takePendingWindowIDs() { openWindow(value: id) }
        }
        .onDisappear { model.windowClosed(windowID) }
        .alert("Tavo", isPresented: Binding(get: { model.alertMessage != nil }, set: { if !$0 { model.alertMessage = nil } })) {
            Button("OK") { model.alertMessage = nil }
        } message: {
            Text(model.alertMessage ?? "")
        }
        .confirmationDialog("This collection is already in Tavo.", isPresented: Binding(get: { model.collectionPrompt != nil }, set: { if !$0 { model.collectionPrompt = nil } }),
                            presenting: model.collectionPrompt) { prompt in
            if prompt.canRelink {
                Button("Use This Folder") { Task { await model.addCollection(at: prompt.url, identity: .relink) } }
                    .keyboardShortcut(.defaultAction)
            }
            Button("Open as a Separate Copy") { Task { await model.addCollection(at: prompt.url, identity: .separate) } }
            Button("Cancel", role: .cancel) {}
        } message: { prompt in
            Text(prompt.canRelink
                 ? "“\(prompt.existing.name)” was at \(prompt.existing.path), which can't be found. Use this folder for it to keep its secret values, local values and environment on this Mac, or open it as a separate copy that starts without them."
                 : "“\(prompt.existing.name)” is already open from \(prompt.existing.path). This folder is a copy; it opens separately, without that copy's secret values and local values on this Mac.")
        }
        .modifier(VariablePromptPresenter(isActive: session?.variablesManager == nil))
    }
}

private struct WindowContent: View {
    @Environment(AppModel.self) private var model
    @Bindable var session: WindowSession

    var body: some View {
        let editor = session.selection.flatMap(model.editor(for:))
        NavigationSplitView {
            SidebarView(session: session)
                .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 240)
        } detail: {
            VStack(spacing: 0) {
                TabBar(session: session)
                Hairline()
                if let item = session.selection, let editor {
                    RequestEditorView(editor: editor, session: session)
                        .id(item)
                        .focusedSceneValue(\.activeEditor, editor)
                } else {
                    EmptyRequestView(session: session)
                }
            }
            .modifier(WindowToolbar(editor: editor, session: session))
        }
        .focusedSceneValue(\.windowSession, session)
        // A sheet, so the window behind it (the toolbar's environment menu included) waits while it is open.
        .sheet(item: $session.variablesManager) { request in
            VariablesManager(request: request, editor: editor)
        }
        .sheet(item: $session.exporting) { request in
            ExportSheet(request: request, collection: model.collection(request.collection))
        }
        .sheet(item: $session.importing) { request in
            ImportSheet(request: request)
        }
        .confirmationDialog(
            "Do you want to save the changes to “\(session.closing.flatMap(model.openEditor(for:))?.draft.name ?? "")”?",
            isPresented: Binding(get: { session.closing != nil }, set: { if !$0 { session.closing = nil } }),
            presenting: session.closing
        ) { item in
            Button("Save") { Task { await saveAndClose(item) } }
            Button("Don't Save", role: .destructive) { model.close(item, in: session, discarding: true) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Your changes will be lost if you don't save them.")
        }
    }

    private func saveAndClose(_ item: SidebarItem) async {
        guard let editor = model.openEditor(for: item) else { return }
        await model.save(editor)
        if !editor.hasUnsavedChanges { model.close(editor.item, in: session) }
    }
}

/// The environment menu and Environments and Variables, at the toolbar's trailing edge.
private struct WindowToolbar: ViewModifier {
    let editor: RequestEditor?
    let session: WindowSession

    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            // The selected tab names the request and marks unsaved changes; repeating both in the toolbar,
            // right above it and off the content's margin, only doubled them. The window keeps its title
            // (Window menu, Mission Control). Without a title the actions would move to the leading edge,
            // so a flexible spacer keeps them at the trailing one.
            content
                .toolbar {
                    ToolbarSpacer(.flexible)
                    actions
                }
                .toolbar(removing: .title)
        } else {
            // Before macOS 26 there is no toolbar spacer: keep the title, at the detail column's start.
            content
                .toolbar { actions }
                .toolbarRole(.editor)
        }
    }

    @ToolbarContentBuilder
    private var actions: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            EnvironmentMenu(editor: editor, session: session)
            Button("Environments and Variables", systemImage: "curlybraces") { session.showVariables() }
                .help("Environments and Variables (⌥⌘0)")
        }
    }
}

/// Actions for an empty tab bar; the first launch still opens a scratch request directly.
private struct EmptyRequestView: View {
    @Environment(AppModel.self) private var model
    let session: WindowSession

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Image(systemName: "arrow.left.arrow.right")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 5) {
                Text("Start a request")
                    .font(.title2.weight(.medium))
                Text("Create a request or open a collection to get started.")
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 0) {
                action("New Request", shortcut: "⌘N") { model.newTab(in: session) }
                action("Open Collection…", shortcut: "⌘O") {
                    Task {
                        if let collection = await model.presentOpenPanel(), let first = collection.snapshot?.requests.first {
                            model.open(.request(collection: collection.id, request: first.id), in: session, preview: true)
                        }
                    }
                }
                if !session.closed.isEmpty {
                    action("Reopen Closed Tab", shortcut: "⇧⌘T") { model.reopenClosedTab(in: session) }
                }
            }
        }
        .frame(width: 340, alignment: .leading)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func action(_ title: String, shortcut: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack {
                Text(title)
                Spacer(minLength: 20)
                Text(shortcut).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .frame(minHeight: 36)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help("\(title) (\(shortcut))")
    }
}

/// Presents questions and notices about variable changes, wherever they come from: on the window, or on
/// its Environments and Variables sheet while that is open.
struct VariablePromptPresenter: ViewModifier {
    @Environment(AppModel.self) private var model
    var isActive = true

    func body(content: Content) -> some View {
        content
            .confirmationDialog(title, isPresented: Binding(get: { isActive && isQuestion }, set: { if !$0 { model.variablePrompt = nil } }), presenting: model.variablePrompt) { prompt in
                switch prompt {
                case .sensitive(_, let scope, let collectionID, let bindings):
                    let collection = collectionID.flatMap(model.collection)
                    Button("Store in Keychain") { Task { await model.saveBindings(bindings, scope: scope, in: collection, credentials: .storeInKeychain) } }
                        .keyboardShortcut(.defaultAction)
                    Button("Save as Plain Text", role: .destructive) { Task { await model.saveBindings(bindings, scope: scope, in: collection, credentials: .plainText) } }
                case .sensitiveOverride(_, let bindingID, let collectionID, let value):
                    Button("Save on This Mac", role: .destructive) {
                        if let collection = model.collection(collectionID), let binding = model.bindings(.collection, in: collection).first(where: { $0.id == bindingID })
                            ?? collection.snapshot?.environments.flatMap(\.document.variables).first(where: { $0.id == bindingID }) {
                            model.setOverride(value, for: binding, in: collection, credentials: .plainText)
                        }
                    }
                case .notice:
                    EmptyView()
                }
                Button("Cancel", role: .cancel) {}
            } message: { prompt in
                switch prompt {
                case .sensitive(let names, let scope, _, _):
                    Text("\(names.joined(separator: ", ")) look like credentials. " + (scope == .global
                        ? "Global values are kept in Tavo's local settings file; the Keychain is safer."
                        : "Collection files are plain text and often shared through Git; the Keychain keeps them on this Mac only."))
                case .sensitiveOverride(let name, _, _, _):
                    Text("The local value of \(name) looks like a credential. Local values are kept in Tavo's settings file on this Mac, readable only by you but not encrypted. To keep it in the Keychain, make the variable secret instead.")
                case .notice: EmptyView()
                }
            }
            .alert(noticeTitle, isPresented: Binding(get: { if isActive, case .notice = model.variablePrompt { true } else { false } }, set: { if !$0 { model.variablePrompt = nil } })) {
                Button("OK") { model.variablePrompt = nil }
            } message: {
                if case .notice(_, let message) = model.variablePrompt { Text(message) }
            }
    }

    private var isQuestion: Bool {
        switch model.variablePrompt {
        case .sensitive, .sensitiveOverride: true
        default: false
        }
    }

    private var title: String {
        switch model.variablePrompt {
        case .sensitive: "Store these values in the Keychain?"
        case .sensitiveOverride: "Keep this value as plain text on this Mac?"
        default: ""
        }
    }

    private var noticeTitle: String {
        if case .notice(let title, _) = model.variablePrompt { return title }
        return ""
    }
}

/// Open requests of the window, Xcode-style: an italic title marks the preview tab, which the next
/// request opened from the sidebar replaces until it is edited or double-clicked.
private struct TabBar: View {
    @Environment(AppModel.self) private var model
    let session: WindowSession

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 0) {
                ForEach(session.tabs, id: \.item) { tab in
                    TabButton(tab: tab, session: session)
                    // Inset, so the dividers separate titles without boxing them in.
                    Hairline(axis: .vertical).padding(.vertical, 10)
                }
                Button("New Tab", systemImage: "plus") { model.newTab(in: session) }
                    .buttonStyle(ContainedIconButtonStyle())
                    .padding(.horizontal, 8)
                    .help("New Tab (⌘T)")
            }
        }
        .frame(height: RequestBar.barHeight)
        .background(.bar)
    }
}

private struct TabButton: View {
    @Environment(AppModel.self) private var model
    let tab: WindowSession.Tab
    let session: WindowSession
    @State private var isHovered = false

    var body: some View {
        let editor = model.openEditor(for: tab.item)
        let title = editor?.draft.name ?? "Request"
        let isSelected = session.selection == tab.item
        let isEdited = editor?.hasUnsavedChanges == true
        HStack(spacing: 8) {
            Button {
                session.selection = tab.item
            } label: {
                HStack(spacing: 6) {
                    MethodLabel(method: editor?.draft.http.method ?? "")
                    Text(title)
                        .italic(tab.isPreview)
                        .lineLimit(1)
                        .foregroundStyle(isSelected ? .primary : .secondary)
                }
                .frame(maxHeight: .infinity)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .simultaneousGesture(TapGesture(count: 2).onEnded { session.pin(tab.item) })

            // The close button and the edited dot share one slot, as in Xcode: the dot marks unsaved
            // changes, and turns into the close button on hover.
            ZStack {
                if isEdited && !isHovered {
                    Circle().fill(.secondary).frame(width: 6, height: 6).accessibilityHidden(true)
                }
                Button("Close \(title)", systemImage: "xmark") { requestClose() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .opacity(isHovered || (isSelected && !isEdited) ? 1 : 0)
            }
            .frame(width: 16, height: 16)
        }
        // The method starts at the content's margin, in line with the URL bar below.
        .padding(.leading, RequestBar.margin)
        .padding(.trailing, 10)
        .frame(maxHeight: .infinity)
        // The selected tab takes the editor's background, so it reads as the page below; the others sit on the bar.
        .background(isSelected ? Color(nsColor: .windowBackgroundColor) : .clear)
        .onHover { isHovered = $0 }
        .contextMenu {
            if tab.isPreview { Button("Keep Open") { session.pin(tab.item) } }
            Button("Close Tab") { requestClose() }
            Button("Close Other Tabs") {
                for other in session.tabs where other.item != tab.item && !model.closingNeedsConfirmation(other.item, in: session) {
                    model.close(other.item, in: session)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title + (isEdited ? ", edited" : "") + (tab.isPreview ? ", preview" : ""))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func requestClose() {
        if model.closingNeedsConfirmation(tab.item, in: session) {
            session.selection = tab.item
            session.closing = tab.item
        } else {
            model.close(tab.item, in: session)
        }
    }
}
